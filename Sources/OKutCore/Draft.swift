import CoreMedia
import Foundation

public enum EditTime {
    public static let scale: Int32 = 60_000

    public static func cm(_ ticks: Int64) -> CMTime {
        CMTime(value: ticks, timescale: scale)
    }

    public static func ticks(_ time: CMTime) -> Int64 {
        CMTimeConvertScale(time, timescale: scale, method: .roundTowardZero).value
    }

    public static func seconds(_ ticks: Int64) -> Double {
        Double(ticks) / Double(scale)
    }
}

public struct FrameGrid {
    public let frameTicks: Int64

    fileprivate init(frameTicks: Int64) {
        self.frameTicks = frameTicks
    }

    public func atOrBefore(_ position: Int64) -> Int64 {
        max(0, position) / frameTicks * frameTicks
    }

    public func atOrAfter(_ position: Int64) -> Int64 {
        let lower = atOrBefore(position)
        return lower < position ? lower + frameTicks : lower
    }

    public func nearest(to position: Int64) -> Int64 {
        let position = max(0, position)
        let lower = atOrBefore(position)
        let remainder = position - lower
        return remainder >= frameTicks - remainder ? lower + frameTicks : lower
    }

    public func cursor(at position: Int64, duration: Int64) -> Int64 {
        min(nearest(to: position), atOrAfter(duration))
    }

    public func lastFrame(of duration: Int64) -> Int64 {
        atOrBefore(max(0, duration - 1))
    }
}

public struct Canvas: Codable, Equatable, Sendable {
    public static let maximumOutputFrameRate = 120
    public static let minimumOutputFrameTicks = Int64(EditTime.scale) / Int64(maximumOutputFrameRate)
    public let width: Int
    public let height: Int
    public let frameTicks: Int64

    public static let standard = Canvas(width: 1920, height: 1080, frameTicks: 2000)

    public init(width: Int, height: Int, frameTicks: Int64) {
        self.width = max(2, width - width % 2)
        self.height = max(2, height - height % 2)
        self.frameTicks = frameTicks > 0 ? frameTicks : Self.standard.frameTicks
    }

    public var frameRate: Double {
        Double(EditTime.scale) / Double(frameTicks)
    }

    public var frameGrid: FrameGrid { FrameGrid(frameTicks: frameTicks) }

    public var frameRateLabel: String {
        frameRate.formatted(.number.precision(.fractionLength(0...2)))
    }
}

package struct GeneratedSoundCue: Codable, Equatable, Sendable {
    package let offsetTicks: Int64
    package let asset: Media

    package init(offsetTicks: Int64, asset: Media) {
        self.offsetTicks = offsetTicks
        self.asset = asset
    }
}

public struct Media: Codable, Identifiable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case video, image, audio, text, aiPlaceholder

        public var isStill: Bool { self == .image || self == .text || self == .aiPlaceholder }

        public var trackKind: TimelineTrack.Kind {
            switch self {
            case .video, .image, .aiPlaceholder: return .video
            case .audio: return .audio
            case .text: return .text
            }
        }
    }

    public let id: UUID
    public let url: URL?
    public let start: Int64
    public let duration: Int64
    public let canvas: Canvas
    public let hasAudio: Bool
    package var generatedSounds: [GeneratedSoundCue]?
    fileprivate var compoundContents: TimelineClipboard?
    package var isCompound: Bool { compoundContents != nil }
    private let mediaKind: Kind?
    fileprivate enum AILibraryRole: String, Codable { case segmentSource, savedOutput }
    fileprivate var aiLibraryRole: AILibraryRole?
    package let aiSegmentNumber: Int?
    package fileprivate(set) var aiVideoMode: AIVideoMode?
    private(set) var linkedSourceMediaID: UUID?
    public var kind: Kind { mediaKind ?? .video }

    public init(id: UUID = UUID(), url: URL?, start: Int64, duration: Int64, canvas: Canvas, hasAudio: Bool,
                kind: Kind = .video, aiSegmentNumber: Int? = nil) {
        self.id = id
        self.url = url
        self.start = start
        self.duration = duration
        self.canvas = canvas
        self.hasAudio = hasAudio
        mediaKind = kind == .video ? nil : kind
        self.aiSegmentNumber = aiSegmentNumber
    }

    fileprivate func asCodexVideo(number: Int) -> Media {
        var asset = Media(url: url, start: start, duration: duration, canvas: canvas, hasAudio: hasAudio,
                          kind: kind, aiSegmentNumber: number)
        asset.generatedSounds = generatedSounds
        asset.aiVideoMode = .codexTask
        if hasAudio { asset.linkedSourceMediaID = linkedSourceMediaID ?? id }
        return asset
    }

    public var name: String { aiSegmentNumber.map(AIVideoSegment.name(for:)) ?? url?.deletingPathExtension().lastPathComponent ?? "文本" }
    public var fileName: String { aiSegmentNumber == nil && !isCompound ? url?.lastPathComponent ?? name : name }

    package static func isReadableSource(_ url: URL?) -> Bool {
        guard let url, url.isFileURL else { return false }
        let path = url.path
        let files = FileManager.default
        var isDirectory: ObjCBool = false
        return files.fileExists(atPath: path, isDirectory: &isDirectory)
            && !isDirectory.boolValue && files.isReadableFile(atPath: path)
    }

    private enum CodingKeys: String, CodingKey {
        case id, url, projectPath, start, duration, canvas, hasAudio, mediaKind, aiSegmentNumber, aiVideoMode, compoundContents
        case linkedSourceMediaID, aiLibraryRole, generatedSounds
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(UUID.self, forKey: .id)
        let recordedURL: URL?
        if let path = try fields.decodeIfPresent(String.self, forKey: .projectPath) {
            guard let directory = decoder.userInfo[.draftProjectDirectory] as? URL,
                  let file = DraftStore.projectFile(at: path, in: directory) else {
                throw DecodingError.dataCorruptedError(forKey: .projectPath, in: fields,
                                                       debugDescription: "Invalid project media path")
            }
            recordedURL = file
        } else {
            recordedURL = try fields.decodeIfPresent(URL.self, forKey: .url)
        }
        start = try fields.decode(Int64.self, forKey: .start)
        duration = try fields.decode(Int64.self, forKey: .duration)
        canvas = try fields.decode(Canvas.self, forKey: .canvas)
        hasAudio = try fields.decode(Bool.self, forKey: .hasAudio)
        generatedSounds = try fields.decodeIfPresent([GeneratedSoundCue].self, forKey: .generatedSounds)
        compoundContents = try fields.decodeIfPresent(TimelineClipboard.self, forKey: .compoundContents)
        mediaKind = try fields.decodeIfPresent(Kind.self, forKey: .mediaKind)
        aiSegmentNumber = try fields.decodeIfPresent(Int.self, forKey: .aiSegmentNumber)
        aiVideoMode = try fields.decodeIfPresent(AIVideoMode.self, forKey: .aiVideoMode)
        aiLibraryRole = try fields.decodeIfPresent(AILibraryRole.self, forKey: .aiLibraryRole)
        if aiSegmentNumber != nil || aiLibraryRole == .savedOutput, let original = recordedURL,
           let root = decoder.userInfo[.aiWorkspaceDirectory] as? URL, !Self.isReadableSource(original) {
            let backup = root.appendingPathComponent("生成素材").appendingPathComponent(id.uuidString)
                .appendingPathComponent("画面").appendingPathExtension(original.pathExtension.lowercased())
            url = Self.isReadableSource(backup) ? backup : original
        } else { url = recordedURL }
        linkedSourceMediaID = try fields.decodeIfPresent(UUID.self, forKey: .linkedSourceMediaID)
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encodeIfPresent(generatedSounds, forKey: .generatedSounds)
        try fields.encodeIfPresent(compoundContents, forKey: .compoundContents)
        try fields.encode(id, forKey: .id)
        if let url, let directory = encoder.userInfo[.draftProjectDirectory] as? URL,
           let relative = DraftStore.projectPath(for: url, in: directory) {
            try fields.encode(relative, forKey: .projectPath)
        } else {
            try fields.encodeIfPresent(url, forKey: .url)
        }
        try fields.encode(start, forKey: .start)
        try fields.encode(duration, forKey: .duration)
        try fields.encode(canvas, forKey: .canvas)
        try fields.encode(hasAudio, forKey: .hasAudio)
        try fields.encodeIfPresent(mediaKind, forKey: .mediaKind)
        try fields.encodeIfPresent(aiSegmentNumber, forKey: .aiSegmentNumber)
        try fields.encodeIfPresent(aiVideoMode, forKey: .aiVideoMode)
        try fields.encodeIfPresent(aiLibraryRole, forKey: .aiLibraryRole)
        try fields.encodeIfPresent(linkedSourceMediaID, forKey: .linkedSourceMediaID)
    }
}

public struct Clip: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID = UUID()
    var portraitOrigin: CirclePortrait.Origin?
    public fileprivate(set) var mediaID: UUID
    package fileprivate(set) var soundOwnerID: UUID?
    package fileprivate(set) var embeddedAudio: Bool?
    fileprivate var pitchFollowsSpeed: Bool?
    package var changesPitch: Bool { pitchFollowsSpeed == true }
    fileprivate var aiPrompt: String?
    package fileprivate(set) var aiTitle: String?
    package fileprivate(set) var aiCodexTaskOutput: AICodexTaskOutput?
    public var start: Int64
    public var duration: Int64
    public fileprivate(set) var videoAdjustments: VideoAdjustments?
    public fileprivate(set) var textStyle: TextStyle?
    fileprivate(set) var audioVideoLink: UUID?
    public fileprivate(set) var speed: ClipSpeed?
    public fileprivate(set) var audio: ClipAudio?

    public var sourceDuration: Int64 { speed?.sourceDuration ?? duration }
    public var timeMap: ClipTimeMap { ClipTimeMap(sourceDuration: sourceDuration, speed: speed, duration: duration) }

    public init(mediaID: UUID, start: Int64, duration: Int64) {
        self.mediaID = mediaID
        self.start = start
        self.duration = duration
    }
}

extension Clip {
    @discardableResult
    package mutating func updatePicture(_ edit: (inout VideoAdjustments) -> Void) -> Bool {
        let original = videoAdjustments ?? VideoAdjustments()
        var settings = original
        edit(&settings)
        guard settings != original else { return false }
        videoAdjustments = settings == VideoAdjustments() ? nil : settings
        return true
    }

    @discardableResult
    package mutating func updateAudio(_ edit: (inout ClipAudio) -> Void) -> Bool {
        let original = audio ?? ClipAudio()
        var settings = original
        edit(&settings)
        guard settings != original else { return false }
        audio = settings == ClipAudio() ? nil : settings
        return true
    }

    package mutating func updateText(_ edit: (inout TextStyle) -> Void) {
        guard var style = textStyle else { return }
        edit(&style)
        style.fontSize = min(1000, max(6, style.fontSize))
        textStyle = style
    }

    func renderedLayer(media: Media, geometry: VideoAdjustments?) -> Clip {
        var result = Clip(mediaID: media.id, start: media.start, duration: duration)
        result.id = id
        result.videoAdjustments = geometry
        result.aiTitle = aiTitle
        return result
    }
}

public struct PlacedClip: Codable, Identifiable, Equatable, Sendable {
    public fileprivate(set) var clip: Clip
    public fileprivate(set) var position: Int64
    public var id: UUID { clip.id }
    public var end: Int64 { position + clip.duration }
}

private struct ClipAlignment: Hashable {
    let mediaID: UUID
    let sourceStart: Int64
    let duration: Int64
    let position: Int64

    init(_ placement: PlacedClip, linkedSource: UUID?) {
        mediaID = linkedSource ?? placement.clip.mediaID
        sourceStart = placement.clip.start
        duration = placement.clip.duration
        position = placement.position
    }

    init(_ placement: PlacedClip) {
        self.init(placement, linkedSource: nil)
    }
}

private struct LinkedAlignment: Hashable {
    let link: UUID
    let alignment: ClipAlignment

    init?(_ placement: PlacedClip, sources: [UUID: UUID]) {
        guard let link = placement.clip.audioVideoLink else { return nil }
        self.link = link
        alignment = ClipAlignment(placement, linkedSource: sources[placement.clip.mediaID])
    }
}

public struct TimelineTrack: Codable, Identifiable, Equatable, Sendable {
    public enum Kind: Equatable { case video, text, audio }

    public let id: UUID
    public fileprivate(set) var isPrimary: Bool
    public fileprivate(set) var sourceVideoTrackID: UUID?
    public var isAudio: Bool { sourceVideoTrackID != nil }
    public var kind: Kind { isAudio ? .audio : (isTextTrack == true ? .text : .video) }
    fileprivate var isTextTrack: Bool?
    public fileprivate(set) var placements: [PlacedClip]

    fileprivate init(isPrimary: Bool = false, sourceVideoTrackID: UUID? = nil, isText: Bool = false,
                     placements: [PlacedClip] = []) {
        id = UUID()
        self.isPrimary = isPrimary
        self.sourceVideoTrackID = sourceVideoTrackID
        isTextTrack = isText ? true : nil
        self.placements = placements
    }

    public var end: Int64 { placements.last?.end ?? 0 }
    /// Editing keeps clips ordered and non-overlapping within each lane.
    /// Include both boundaries so a partially visible clip or its trim handle stays interactive.
    public func placements(intersecting range: ClosedRange<Int64>) -> ArraySlice<PlacedClip> {
        func firstIndex(where matches: (PlacedClip) -> Bool, from start: Int) -> Int {
            var low = start, high = placements.count
            while low < high {
                let mid = low + (high - low) / 2
                if matches(placements[mid]) { high = mid } else { low = mid + 1 }
            }
            return low
        }
        let first = firstIndex(where: { $0.end >= range.lowerBound }, from: 0)
        let end = firstIndex(where: { $0.position > range.upperBound }, from: first)
        return placements[first..<end]
    }

}

public struct TimelineDrop: Equatable {
    public enum Destination: Equatable {
        case track(UUID)
        case newTrack(before: UUID?)
    }

    public let destination: Destination
    public let position: Int64

    public init(destination: Destination, position: Int64) {
        self.destination = destination
        self.position = position
    }
}

public struct TimelineSnapping {
    public let playhead: Int64
    public let rulerStep: Int64
    public let tolerance: Int64
    public let held: TimelinePlacement?
    public let releaseTolerance: Int64

    public init(playhead: Int64, rulerStep: Int64, tolerance: Int64,
                held: TimelinePlacement? = nil, releaseTolerance: Int64? = nil) {
        self.playhead = playhead
        self.rulerStep = rulerStep
        self.tolerance = tolerance
        self.held = held
        self.releaseTolerance = max(tolerance, releaseTolerance ?? tolerance)
    }
}

public struct TimelinePlacement: Equatable {
    public let position: Int64
    public let guide: Int64?
}

public enum TimelineClipEdge: Equatable {
    case leading, trailing
}

public struct TimelineGroupPlacement: Equatable {
    public let anchor: TimelinePlacement
    public let offset: Int64
}

/// Stable routing and obstacles for the whole selection while the pointer is over a drop target.
package struct TimelineGroupTransfer: Equatable {
    package struct Lane: Equatable {
        let source: TimelineTrack
        package let destination: TimelineDrop.Destination
        package let clips: [PlacedClip]
        let receiving: TimelineTrack?
    }
    package let lanes: [Lane]
    let ids: Set<UUID>
    let anchor: PlacedClip
    let earliest: Int64
    let snapLane: Int
}

/// The selected clips and collision limits stay fixed for the duration of a group drag.
package struct TimelineGroupLimits: Equatable {
    fileprivate let origin: Int64
    fileprivate let bounds: ClosedRange<Int64>
    fileprivate let duration: Int64
    fileprivate let firstSnapLane: Int
}

public struct TimelineClipboard: Codable, Equatable, Sendable {
    fileprivate let tracks: [TimelineTrack]
    fileprivate let media: [Media]
}

package struct TimelineSpeechAudio: Equatable {
    package let duration: Int64
    package let tracks: [TimelineTrack]
    package let media: [Media]

    init(duration: Int64, audioTracks: [TimelineTrack], library: [Media]) {
        self.duration = duration
        tracks = audioTracks.filter { !$0.placements.isEmpty }
        let ids = Set(tracks.lazy.flatMap(\.placements).map(\.clip.mediaID))
        media = library.filter { ids.contains($0.id) }
    }
}

package enum AIFrameBoundary: CaseIterable {
    case start, end
}

private enum AIFrameError: LocalizedError {
    case negative, outOfBounds, reversed

    var errorDescription: String? {
        switch self {
        case .negative: "帧号从 0 开始。"
        case .outOfBounds: "帧号超出了当前时间线。"
        case .reversed: "开始帧必须早于或等于结束帧。"
        }
    }
}

package struct AIVideoSegment: Identifiable, Codable, Equatable {
    package enum Status: String {
        case incomplete, ready, generating, completed, failed
    }

    package let id: UUID
    package let number: Int
    package fileprivate(set) var startFrame: Int64?
    package fileprivate(set) var endFrame: Int64?
    package fileprivate(set) var prompt: String? = nil
    package fileprivate(set) var title: String? = nil

    private static let numbers: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "zh_Hans_CN")
        formatter.numberStyle = .spellOut
        return formatter
    }()
    fileprivate static func name(for number: Int) -> String {
        "AI片段" + (numbers.string(from: NSNumber(value: number)) ?? String(number))
    }
    package var name: String { title ?? Self.name(for: number) }

    static func cleanedTitle(_ text: String?) -> String? {
        let line = text?.split(whereSeparator: \.isNewline).first ?? ""
        let clean = line.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "#*「」《》\"“”`。")))
        return clean.isEmpty ? nil : String(clean.prefix(32))
    }

    package func frame(at boundary: AIFrameBoundary) -> Int64? {
        boundary == .start ? startFrame : endFrame
    }

    package func status(media: Media?, isGenerating: Bool, hasFailed: Bool = false) -> Status {
        if isGenerating { return .generating }
        if hasFailed { return .failed }
        if let media, media.kind == .video, media.url != nil { return .completed }
        guard let startFrame, let endFrame, startFrame >= 0, endFrame >= startFrame,
              let prompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .incomplete
        }
        return .ready
    }

    fileprivate static func placed(_ item: PlacedClip, number: Int, grid: FrameGrid) -> Self {
        let last = grid.lastFrame(of: item.end)
        let start = min(last, grid.atOrAfter(item.position))
        return Self(id: item.id, number: number, startFrame: start / grid.frameTicks,
                    endFrame: last / grid.frameTicks, prompt: item.clip.aiPrompt, title: item.clip.aiTitle)
    }
}

public struct Draft: Codable {
    public var name = "未命名草稿"
    public var captionManuscript: String?
    package var speechCut: SpeechCutSession?
    private var pendingAISegments: [AIVideoSegment] = []
    // Once placed, the clip is the source of both frame bounds, including after timeline edits.
    package var aiVideoSegments: [AIVideoSegment] {
        let numbers = Dictionary(media.compactMap { item in
            item.aiSegmentNumber.map { (item.id, $0) }
        }, uniquingKeysWith: { first, _ in first })
        let grid = frameGrid
        var result = pendingAISegments
        if !numbers.isEmpty {
            for track in tracks {
                for item in track.placements {
                    guard let number = numbers[item.clip.mediaID] else { continue }
                    result.append(AIVideoSegment.placed(item, number: number, grid: grid))
                }
            }
        }
        return result.sorted { $0.number < $1.number }
    }

    package func aiVideoStatus(for item: PlacedClip, media: Media, isGenerating: Bool, hasFailed: Bool = false) -> AIVideoSegment.Status? {
        guard let number = media.aiSegmentNumber else { return nil }
        return AIVideoSegment.placed(item, number: number, grid: frameGrid).status(media: media, isGenerating: isGenerating, hasFailed: hasFailed)
    }
    public var media: [Media] = []
    private var hiddenLibraryMediaIDs: Set<UUID> = []
    package var soundEffectIDs: Set<UUID> = []
    package var mediaFolders: [MediaLibraryFolder] = []
    package var soundEffectFolders: [LibrarySourceFolder] = []
    package struct LibraryAssets {
        package var ordinary: [Media] = []
        package var aiFiles: [Media] = []
    }

    package var libraryMedia: [Media] { libraryAssets().ordinary }

    /// Older folder drops also registered every directory inside nested OKut projects.
    package mutating func discardNestedProjectImports() -> Bool {
        let registered = Set(mediaFolders.map { $0.id.path })
        let projects = mediaFolders.compactMap { folder -> [String]? in
            guard registered.contains(folder.id.deletingLastPathComponent().path),
                  DraftStore.isProjectDirectory(folder.id) else { return nil }
            return folder.id.pathComponents
        }
        guard !projects.isEmpty else { return false }
        var excluded = Set<UUID>()
        mediaFolders.removeAll { folder in
            let path = folder.id.pathComponents
            guard projects.contains(where: { path.starts(with: $0) }) else { return false }
            excluded.formUnion(folder.mediaIDs)
            return true
        }
        for folder in mediaFolders { excluded.subtract(folder.mediaIDs) }
        excluded.subtract(soundEffectIDs)
        hiddenLibraryMediaIDs.formUnion(libraryMedia.lazy.map(\.id).filter { excluded.contains($0) })
        return true
    }

    /// A timeline segment and its imported backing file may have different IDs.
    /// Only the library presentation is grouped. Tracks and saved results retain their source IDs.
    package func libraryAssets(generatedDirectory: URL? = nil) -> LibraryAssets {
        let placed = Set(tracks.lazy.flatMap(\.placements).map(\.clip.mediaID))
        let aiVideos = media.filter { $0.kind == .video && ($0.aiSegmentNumber != nil || $0.aiLibraryRole != nil) }
        let owned = Set(aiVideos.compactMap { $0.url?.standardizedFileURL })
        let onTimeline = Set(aiVideos.lazy.filter { $0.aiSegmentNumber != nil && placed.contains($0.id) }
            .compactMap { $0.url?.standardizedFileURL })
        let folder = generatedDirectory?.standardizedFileURL.pathComponents
        var shown: Set<URL> = []
        var result = LibraryAssets()
        for asset in media where !hiddenLibraryMediaIDs.contains(asset.id) {
            if asset.kind == .text || asset.kind == .aiPlaceholder { continue }
            if asset.kind == .video, let url = asset.url?.standardizedFileURL {
                let generatedHere = folder.map { url.isFileURL && url.pathComponents.starts(with: $0) } ?? false
                let marked = asset.aiLibraryRole != nil || asset.aiSegmentNumber != nil
                if onTimeline.contains(url) || (!marked && owned.contains(url)) { continue }
                if marked || generatedHere {
                    if shown.insert(url).inserted { result.aiFiles.append(asset) }
                    continue
                }
            }
            if asset.aiSegmentNumber == nil { result.ordinary.append(asset) }
        }
        return result
    }

    private mutating func restoreAILibraryRoles(generatedDirectory: URL?) {
        let outputs = Set(tracks.lazy.flatMap(\.placements).compactMap { $0.clip.aiCodexTaskOutput?.mediaID })
        let backed = Set(media.lazy.filter { $0.aiSegmentNumber != nil }.compactMap { $0.url?.standardizedFileURL })
        let folder = generatedDirectory?.standardizedFileURL.pathComponents
        guard !outputs.isEmpty || !backed.isEmpty || folder != nil else { return }
        for index in media.indices where media[index].kind == .video && media[index].aiSegmentNumber == nil {
            if outputs.contains(media[index].id) { media[index].aiLibraryRole = .savedOutput }
            else if media[index].aiLibraryRole == nil, let url = media[index].url?.standardizedFileURL {
                if backed.contains(url) { media[index].aiLibraryRole = .segmentSource }
                else if let folder, url.isFileURL, url.pathComponents.starts(with: folder) { media[index].aiLibraryRole = .savedOutput }
            }
        }
    }

    @discardableResult
    package mutating func removeFromLibrary(_ id: UUID) -> Bool {
        guard let index = media.firstIndex(where: { $0.id == id && $0.kind != .text && $0.aiSegmentNumber == nil }),
              !hiddenLibraryMediaIDs.contains(id) else { return false }
        // Existing cuts still need the source metadata to keep their timing and edit settings.
        if placements.contains(where: { $0.clip.mediaID == id }) {
            hiddenLibraryMediaIDs.insert(id)
        } else {
            media.remove(at: index)
            soundEffectIDs.remove(id)
            for i in mediaFolders.indices where mediaFolders[i].mediaIDs.contains(id) { mediaFolders[i].mediaIDs.remove(id) }
        }
        return true
    }

    package mutating func restoreToLibrary(_ ids: Set<UUID>) -> Bool {
        guard !hiddenLibraryMediaIDs.isDisjoint(with: ids) else { return false }
        hiddenLibraryMediaIDs.subtract(ids)
        return true
    }

    /// The first track is visually in front. Text and video tracks can appear in either order.
    public private(set) var tracks = [TimelineTrack(isPrimary: true)]
    public private(set) var audioTracks: [TimelineTrack] = []
    public private(set) var canvas: Canvas?
    public private(set) var customCanvas: Canvas?

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case name, captionManuscript, speechCut, aiVideoSegments, media, tracks, audioTracks, clips, canvas, customCanvas, hasAudioVideoLinks
        case hiddenLibraryMediaIDs, soundEffectIDs, soundEffectFolders, mediaFolders
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        name = try fields.decode(String.self, forKey: .name)
        captionManuscript = try fields.decodeIfPresent(String.self, forKey: .captionManuscript)
        speechCut = try fields.decodeIfPresent(SpeechCutSession.self, forKey: .speechCut)
        let storedSegments = try fields.decodeIfPresent([AIVideoSegment].self, forKey: .aiVideoSegments) ?? []
        media = try fields.decode([Media].self, forKey: .media)
        hiddenLibraryMediaIDs = Set(try fields.decodeIfPresent([UUID].self, forKey: .hiddenLibraryMediaIDs) ?? [])
        soundEffectIDs = try fields.decodeIfPresent(Set<UUID>.self, forKey: .soundEffectIDs) ?? []
        mediaFolders = try fields.decodeIfPresent([MediaLibraryFolder].self, forKey: .mediaFolders) ?? []
        soundEffectFolders = try fields.decodeIfPresent([LibrarySourceFolder].self, forKey: .soundEffectFolders) ?? []
        canvas = try fields.decodeIfPresent(Canvas.self, forKey: .canvas)
        customCanvas = try fields.decodeIfPresent(Canvas.self, forKey: .customCanvas)
        if let savedTracks = try fields.decodeIfPresent([TimelineTrack].self, forKey: .tracks) {
            guard savedTracks.filter(\.isPrimary).count == 1 else {
                throw DecodingError.dataCorruptedError(forKey: .tracks, in: fields,
                                                       debugDescription: "Expected one primary video track")
            }
            tracks = savedTracks
        } else {
            let legacy = try fields.decode([Clip].self, forKey: .clips)
            var position: Int64 = 0
            let placements = legacy.map { clip in
                defer { position += clip.duration }
                return PlacedClip(clip: clip, position: position)
            }
            tracks = [TimelineTrack(isPrimary: true, placements: placements)]
        }
        tracks = separatingTextTracks(tracks, media: media)
        if let savedAudio = try fields.decodeIfPresent([TimelineTrack].self, forKey: .audioTracks) {
            audioTracks = savedAudio
        } else {
            let audible = Set(media.filter(\.hasAudio).map(\.id))
            audioTracks = tracks.reversed().compactMap { track in
                let audio = track.placements.filter { audible.contains($0.clip.mediaID) }.map { placement in
                    var copy = placement
                    copy.clip.id = UUID()
                    copy.clip.videoAdjustments = nil
                    return copy
                }
                guard !audio.isEmpty else { return nil }
                return TimelineTrack(sourceVideoTrackID: track.id, placements: audio)
            }
        }
        if try fields.decodeIfPresent(Bool.self, forKey: .hasAudioVideoLinks) != true {
            restoreLegacyAudioVideoLinks()
        }
        for segment in storedSegments { placeAISegment(segment) }
        let generatedDirectory = decoder.userInfo[.generatedMediaDirectory] as? URL
        restoreAILibraryRoles(generatedDirectory: generatedDirectory)
        restoreLooseMediaMembership(generatedDirectory: generatedDirectory)
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(name, forKey: .name)
        try fields.encodeIfPresent(captionManuscript, forKey: .captionManuscript)
        try fields.encodeIfPresent(speechCut, forKey: .speechCut)
        if !pendingAISegments.isEmpty { try fields.encode(pendingAISegments, forKey: .aiVideoSegments) }
        try fields.encode(media, forKey: .media)
        if !hiddenLibraryMediaIDs.isEmpty {
            try fields.encode(hiddenLibraryMediaIDs.sorted { $0.uuidString < $1.uuidString }, forKey: .hiddenLibraryMediaIDs)
        }
        if !soundEffectIDs.isEmpty {
            try fields.encode(soundEffectIDs.sorted { $0.uuidString < $1.uuidString }, forKey: .soundEffectIDs)
        }
        if !mediaFolders.isEmpty { try fields.encode(mediaFolders, forKey: .mediaFolders) }
        if !soundEffectFolders.isEmpty { try fields.encode(soundEffectFolders, forKey: .soundEffectFolders) }
        try fields.encode(tracks, forKey: .tracks)
        try fields.encode(audioTracks, forKey: .audioTracks)
        try fields.encodeIfPresent(canvas, forKey: .canvas)
        try fields.encodeIfPresent(customCanvas, forKey: .customCanvas)
        try fields.encode(true, forKey: .hasAudioVideoLinks)
    }

    @discardableResult
    package mutating func addAIVideoSegment() -> UUID {
        let segment = AIVideoSegment(id: UUID(), number: (aiVideoSegments.last?.number ?? 0) + 1)
        pendingAISegments.append(segment)
        return segment.id
    }

    package mutating func removeAIVideoSegment(_ id: UUID) {
        pendingAISegments.removeAll { $0.id == id }
        if tracks.contains(where: { $0.placements.contains { $0.id == id } }) { remove(id) }
    }

    private mutating func placeAISegment(_ segment: AIVideoSegment, above sourceTrack: UUID? = nil) {
        let step = frameGrid.frameTicks
        guard let first = segment.startFrame, let last = segment.endFrame,
              first >= 0, last >= first, last < Int64.max / 4 / step else {
            removeAIVideoSegment(segment.id)
            pendingAISegments.append(segment)
            return
        }
        let start = first * step, end = (last + 1) * step
        pendingAISegments.removeAll { $0.id == segment.id }
        let oldLane = tracks.firstIndex { lane in lane.placements.contains { $0.id == segment.id } }
        let old = oldLane.flatMap { i in tracks[i].placements.first { $0.id == segment.id } }
        if let oldLane { tracks[oldLane].placements.removeAll { $0.id == segment.id } }
        let sourceID: UUID
        let oldAsset = old.flatMap { item in media.first { $0.id == item.clip.mediaID } }
        let discardVideo = oldAsset?.kind == .video && old?.clip.duration != end - start
        if let old, !discardVideo {
            sourceID = old.clip.mediaID
        } else {
            let asset = Media(url: nil, start: 0, duration: end - start, canvas: renderCanvas,
                              hasAudio: false, kind: .aiPlaceholder, aiSegmentNumber: segment.number)
            media.append(asset)
            sourceID = asset.id
        }
        var clip = (discardVideo ? nil : old?.clip) ?? Clip(mediaID: sourceID, start: 0, duration: end - start)
        clip.aiPrompt = segment.prompt
        clip.aiTitle = segment.title
        if discardVideo, let oldAsset, !placements.contains(where: { $0.clip.mediaID == oldAsset.id }) {
            media.removeAll { $0.id == oldAsset.id }
        }
        clip.duration = end - start
        clip.id = segment.id
        let item = PlacedClip(clip: clip, position: start)
        let sourceIndex = sourceTrack.flatMap { id in tracks.firstIndex { $0.id == id } } ?? primaryIndex
        let ceiling = min(sourceIndex, primaryIndex)
        let upper = tracks.indices.prefix(ceiling).filter { tracks[$0].kind == .video }
        let free = upper.filter { index in
            !tracks[index].placements.contains { $0.position < end && start < $0.end }
        }
        if let lane = oldLane.flatMap({ free.contains($0) ? $0 : nil }) ?? free.last {
            insertPlacement(item, into: &tracks[lane])
        } else {
            tracks.insert(TimelineTrack(placements: [item]), at: upper.first ?? ceiling)
        }
        clearEmptyTracks()
    }

    package mutating func setAIPrompt(_ text: String, for id: UUID) {
        let prompt = text.isEmpty ? nil : text
        if let index = pendingAISegments.firstIndex(where: { $0.id == id }) {
            pendingAISegments[index].prompt = prompt
        } else {
            _ = editTrack(containing: id) { track, index in
                track.placements[index].clip.aiPrompt = prompt
                return true
            }
        }
    }

    package mutating func setAITitle(_ text: String?, for id: UUID) {
        let title = AIVideoSegment.cleanedTitle(text)
        if let index = pendingAISegments.firstIndex(where: { $0.id == id }) {
            pendingAISegments[index].title = title
        } else {
            _ = editTrack(containing: id) { track, index in
                track.placements[index].clip.aiTitle = title
                return true
            }
        }
    }

    package func aiReference(in range: Range<Int64>, hiding generatedID: UUID?) -> Draft {
        var reference = self
        for i in reference.tracks.indices {
            reference.tracks[i].placements.removeAll { $0.end <= range.lowerBound || $0.position >= range.upperBound }
        }
        for i in reference.audioTracks.indices {
            reference.audioTracks[i].placements.removeAll { p in
                p.end <= range.lowerBound || p.position >= range.upperBound ||
                    (generatedID != nil && p.clip.soundOwnerID == generatedID)
            }
        }
        // Keep the target's time span even when it is the only clip. Its previous
        // result must not cover the original footage used to guide a fresh picture.
        if let id = generatedID, let asset = reference.aiMedia(for: id), asset.kind == .video {
            let placeholder = Media(url: nil, start: 0, duration: asset.duration, canvas: asset.canvas,
                                    hasAudio: false, kind: .aiPlaceholder)
            reference.media.append(placeholder)
            _ = reference.editTrack(containing: id) { lane, index in
                lane.placements[index].clip.mediaID = placeholder.id
                lane.placements[index].clip.embeddedAudio = nil
                return true
            }
        }
        return reference
    }

    package func aiMedia(for id: UUID) -> Media? {
        guard let item = tracks.lazy.flatMap(\.placements).first(where: { $0.id == id }) else { return nil }
        return media.first { $0.id == item.clip.mediaID && $0.aiSegmentNumber != nil }
    }

    package mutating func adoptCodexVideo(_ id: UUID, title: String?, prompt: String?) throws {
        guard let lane = track(for: id), lane.kind == .video,
              let item = lane.placements.first(where: { $0.id == id }),
              let source = media.first(where: { $0.id == item.clip.mediaID }),
              source.kind == .video, source.url != nil else {
            throw MCPToolError("请选择已上轨、带源文件的视频片段。")
        }
        if source.aiSegmentNumber == nil {
            if let index = media.firstIndex(where: { $0.id == source.id }), media[index].aiLibraryRole == nil {
                media[index].aiLibraryRole = .segmentSource
            }
            let asset = source.asCodexVideo(number: (aiVideoSegments.last?.number ?? 0) + 1)
            media.append(asset)
            _ = editTrack(containing: id) { lane, index in
                lane.placements[index].clip.mediaID = asset.id
                return true
            }
        }
        if let title { setAITitle(title, for: id) }
        if let prompt { setAIPrompt(prompt, for: id) }
    }

    /// Replace only this placement, including when a split or copy shares the old source.
    package mutating func installAIVideo(_ video: Media, for id: UUID, mode: AIVideoMode, title: String? = nil) throws -> Media {
        guard mode != .codexTask, let old = aiMedia(for: id), let number = old.aiSegmentNumber,
              let item = track(for: id)?.placements.first(where: { $0.id == id }),
              video.kind == .video, !video.hasAudio, let url = video.url, video.canvas == renderCanvas,
              video.duration >= item.clip.duration else { throw AIVideoError.invalidOutput }
        var asset = Media(url: url, start: video.start, duration: video.duration, canvas: video.canvas,
                          hasAudio: video.hasAudio, kind: .video, aiSegmentNumber: number)
        asset.aiVideoMode = mode
        asset.generatedSounds = video.generatedSounds
        media.append(asset)
        _ = editTrack(containing: id) { lane, index in
            var clip = lane.placements[index].clip
            clip.mediaID = asset.id
            clip.start = asset.start
            clip.embeddedAudio = nil
            clip.speed = nil
            if let title = AIVideoSegment.cleanedTitle(title) { clip.aiTitle = title }
            if mode == .picture {
                clip.videoAdjustments = nil
            } else {
                var settings = clip.videoAdjustments ?? VideoAdjustments()
                var key = ChromaKeySettings()
                key.enabled = true
                settings.chromaKey = key
                clip.videoAdjustments = settings
            }
            lane.placements[index].clip = clip
            return true
        }
        let previousLanes = Set(audioTracks.filter { $0.placements.contains { $0.clip.soundOwnerID == id } }.map(\.id))
        for index in audioTracks.indices {
            audioTracks[index].placements.removeAll {
                $0.clip.soundOwnerID == id && $0.position >= item.position && $0.position < item.end
            }
        }
        placeGeneratedSounds(of: asset, for: id, at: item.position, excerpt: 0..<item.clip.duration, reusable: previousLanes)
        clearEmptyTracks()
        if !placements.contains(where: { $0.clip.mediaID == old.id }) { media.removeAll { $0.id == old.id } }
        return asset
    }

    /// Replace the container of an existing full-speed AI visual while preserving its clip ID and inspector edits.
    package mutating func separateAISound(for id: UUID, picture: Media, cues: [GeneratedSoundCue]) throws {
        guard let old = aiMedia(for: id), old.hasAudio, old.kind == .video, let number = old.aiSegmentNumber,
              let item = track(for: id)?.placements.first(where: { $0.id == id }), item.clip.embeddedAudio == true,
              item.clip.speed == nil, picture.kind == .video, !picture.hasAudio, picture.canvas == old.canvas,
              picture.duration == old.duration, picture.start == old.start,
              !cues.isEmpty, cues.allSatisfy({ $0.asset.kind == .audio && $0.offsetTicks >= 0 && $0.offsetTicks < picture.duration })
        else { throw AIVideoError.invalidOutput }
        var visual = Media(url: picture.url, start: picture.start, duration: picture.duration,
                           canvas: picture.canvas, hasAudio: false, aiSegmentNumber: number)
        visual.aiVideoMode = old.aiVideoMode
        visual.generatedSounds = cues
        media.append(visual)
        _ = editTrack(containing: id) { track, index in
            track.placements[index].clip.mediaID = visual.id
            track.placements[index].clip.embeddedAudio = nil
            return true
        }
        let offset = item.clip.start - old.start
        placeGeneratedSounds(of: visual, for: id, at: item.position, excerpt: offset..<(offset + item.clip.duration))
        if !placements.contains(where: { $0.clip.mediaID == old.id }) { media.removeAll { $0.id == old.id } }
    }

    package mutating func saveAICodexTaskVideo(_ video: Media, for id: UUID, title: String?) throws {
        guard let item = track(for: id)?.placements.first(where: { $0.id == id }),
              aiMedia(for: id) != nil, video.kind == .video, video.url != nil,
              video.canvas == renderCanvas, video.duration == item.clip.duration else { throw AIVideoError.invalidOutput }
        let output = AICodexTaskOutput(mediaID: video.id, title: AIVideoSegment.cleanedTitle(title) ?? "Codex 视频")
        _ = editTrack(containing: id) { track, index in
            track.placements[index].clip.aiCodexTaskOutput = output
            return true
        }
        var saved = video
        saved.aiLibraryRole = .savedOutput
        media.append(saved)
    }

    package func aiCodexTaskOutput(for id: UUID) -> AICodexTaskOutput? {
        track(for: id)?.placements.first(where: { $0.id == id })?.clip.aiCodexTaskOutput
    }

    private func selectedVideoTiming(_ selectedIDs: Set<UUID>) -> (range: ClosedRange<Int64>, trackID: UUID)? {
        guard !selectedIDs.isEmpty else { return nil }
        var selected: (clip: PlacedClip, trackID: UUID)?
        for track in tracks where track.kind == .video {
            for placement in track.placements where selectedIDs.contains(placement.id) {
                guard media.first(where: { $0.id == placement.clip.mediaID })?.kind == .video else { continue }
                guard selected == nil else { return nil }
                selected = (placement, track.id)
            }
        }
        guard let selected else { return nil }
        let video = selected.clip
        let grid = frameGrid
        let first = grid.atOrAfter(video.position)
        let last = grid.lastFrame(of: video.end)
        guard first < video.end, first <= last else { return nil }
        return ((first / grid.frameTicks)...(last / grid.frameTicks), selected.trackID)
    }

    package func selectedVideoFrameRange(_ selectedIDs: Set<UUID>) -> ClosedRange<Int64>? {
        selectedVideoTiming(selectedIDs)?.range
    }

    package mutating func fillAIFrames(for id: UUID, from selectedIDs: Set<UUID>) -> Bool {
        guard let timing = selectedVideoTiming(selectedIDs),
              var segment = aiVideoSegments.first(where: { $0.id == id }),
              segment.startFrame != timing.range.lowerBound || segment.endFrame != timing.range.upperBound
        else { return false }
        segment.startFrame = timing.range.lowerBound
        segment.endFrame = timing.range.upperBound
        placeAISegment(segment, above: timing.trackID)
        return true
    }

    package mutating func setAIFrame(_ value: Int64?, at boundary: AIFrameBoundary, for id: UUID) throws {
        guard let segment = aiVideoSegments.first(where: { $0.id == id }) else { return }
        try setAIFrameRange(start: boundary == .start ? value : segment.startFrame,
                            end: boundary == .end ? value : segment.endFrame, for: id)
    }

    package mutating func setAIFrameRange(start: Int64?, end: Int64?, for id: UUID, above sourceTrack: UUID? = nil) throws {
        guard var segment = aiVideoSegments.first(where: { $0.id == id }) else { return }
        guard start != segment.startFrame || end != segment.endFrame else { return }
        for value in [start, end].compactMap({ $0 }) {
            guard value >= 0 else { throw AIFrameError.negative }
            let placeholders = Set(media.lazy.filter { $0.aiSegmentNumber != nil }.map(\.id))
            let footageEnd = allTracks.flatMap(\.placements).filter { !placeholders.contains($0.clip.mediaID) }.map(\.end).max() ?? 0
            if value >= Int64.max / 4 / frameGrid.frameTicks || (footageEnd > 0 && value > frameGrid.lastFrame(of: footageEnd) / frameGrid.frameTicks) {
                throw AIFrameError.outOfBounds
            }
        }
        if let start, let end, start > end { throw AIFrameError.reversed }
        segment.startFrame = start
        segment.endFrame = end
        placeAISegment(segment, above: sourceTrack)
    }

    private var primaryIndex: Int { tracks.firstIndex(where: \.isPrimary)! }
    public var allTracks: [TimelineTrack] { tracks + audioTracks }

    // Reuse the visual lane ID so a live audio-mix update addresses the same AV track.
    static func playbackAudioTracks(visual: [TimelineTrack], audio: [TimelineTrack]) -> [TimelineTrack] {
        audio + visual.compactMap { lane in
            var embedded = lane
            embedded.placements = lane.placements.filter { $0.clip.embeddedAudio == true }
            return embedded.placements.isEmpty ? nil : embedded
        }
    }

    /// Picture settings, text appearance and audio levels can be updated on the current player item.
    /// Source ranges, timing, track order and embedded audio are baked into its AVComposition.
    package func sharesPreviewComposition(with other: Draft) -> Bool {
        func sameTracks(_ lhs: [TimelineTrack], _ rhs: [TimelineTrack]) -> Bool {
            guard lhs.count == rhs.count else { return false }
            return zip(lhs, rhs).allSatisfy { a, b in
                guard a.id == b.id, a.kind == b.kind, a.placements.count == b.placements.count else { return false }
                return zip(a.placements, b.placements).allSatisfy { left, right in
                    let x = left.clip, y = right.clip
                    return left.position == right.position && x.id == y.id && x.mediaID == y.mediaID &&
                        x.start == y.start && x.duration == y.duration && x.speed == y.speed &&
                        x.embeddedAudio == y.embeddedAudio && x.changesPitch == y.changesPitch
                }
            }
        }
        return renderCanvas == other.renderCanvas && media == other.media &&
            sameTracks(tracks, other.tracks) && sameTracks(audioTracks, other.audioTracks)
    }

    /// Reuse the player only when the original media lanes and total clock still match.
    package func changesOnlyTitleTiming(comparedTo old: Draft) -> Bool {
        guard renderCanvas == old.renderCanvas, duration == old.duration, audioTracks == old.audioTracks,
              media == old.media, tracks.count == old.tracks.count else { return false }
        var timingChanged = false
        for (track, previous) in zip(tracks, old.tracks) {
            if track.kind != .text || previous.kind != .text {
                guard track == previous else { return false }
                continue
            }
            guard track.id == previous.id, track.placements.count == previous.placements.count else { return false }
            for (clip, prior) in zip(track.placements, previous.placements) {
                guard clip.id == prior.id, clip.clip.mediaID == prior.clip.mediaID,
                      clip.clip.embeddedAudio != true, prior.clip.embeddedAudio != true else { return false }
                if clip.position != prior.position || clip.end != prior.end { timingChanged = true }
            }
        }
        return timingChanged
    }

    var playbackAudioTracks: [TimelineTrack] { Self.playbackAudioTracks(visual: tracks, audio: audioTracks) }
    public var duration: Int64 { allTracks.map(\.end).max() ?? 0 }
    public var placements: [PlacedClip] { allTracks.flatMap(\.placements) }
    public var clips: [Clip] { placements.map(\.clip) }
    public var clipCount: Int { allTracks.reduce(0) { $0 + $1.placements.count } }

    public func track(for clip: UUID) -> TimelineTrack? {
        allTracks.first { track in track.placements.contains { $0.id == clip } }
    }

    public func alignedCounterparts(for ids: Set<UUID>) -> Set<UUID> {
        guard !ids.isEmpty else { return [] }
        let video = tracks.lazy.flatMap(\.placements)
        let audio = audioTracks.lazy.flatMap(\.placements)
        let sources = Dictionary(media.compactMap { asset in asset.linkedSourceMediaID.map { (asset.id, $0) } },
                                 uniquingKeysWith: { first, _ in first })
        func alignment(_ item: PlacedClip) -> LinkedAlignment? { LinkedAlignment(item, sources: sources) }
        let videoKeys = Set(video.filter { ids.contains($0.id) }.compactMap(alignment))
        let audioKeys = Set(audio.filter { ids.contains($0.id) }.compactMap(alignment))
        let matchedAudio = audio.compactMap { placement in
            alignment(placement).flatMap { videoKeys.contains($0) ? placement.id : nil }
        }
        let matchedVideo = video.compactMap { placement in
            alignment(placement).flatMap { audioKeys.contains($0) ? placement.id : nil }
        }
        return Set(matchedVideo).union(matchedAudio)
    }

    private mutating func restoreLegacyAudioVideoLinks() {
        let audibleVideo = Set(media.filter { $0.kind == .video && $0.hasAudio }.map(\.id))
        let videoGroups = Dictionary(grouping: tracks.flatMap(\.placements).filter { audibleVideo.contains($0.clip.mediaID) },
                                     by: ClipAlignment.init)
        let audioGroups = Dictionary(grouping: audioTracks.flatMap(\.placements).filter { audibleVideo.contains($0.clip.mediaID) },
                                     by: ClipAlignment.init)
        var links: [UUID: UUID] = [:]
        for (alignment, video) in videoGroups {
            // Old drafts only have enough information to restore unambiguous aligned pairs.
            guard video.count == 1, let audio = audioGroups[alignment], audio.count == 1 else { continue }
            let link = video[0].id
            links[video[0].id] = link
            links[audio[0].id] = link
        }
        for index in tracks.indices { tracks[index].restoreAudioVideoLinks(links) }
        for index in audioTracks.indices { audioTracks[index].restoreAudioVideoLinks(links) }
    }
    public var renderCanvas: Canvas { customCanvas ?? canvas ?? .standard }
    public var frameGrid: FrameGrid { renderCanvas.frameGrid }

    private func automaticCanvas(for media: Media) -> Canvas {
        let source = media.canvas
        if media.kind == .image {
            let scale = min(1, 3840 / Double(max(source.width, source.height)))
            return Canvas(width: Int(Double(source.width) * scale), height: Int(Double(source.height) * scale),
                          frameTicks: Canvas.standard.frameTicks)
        }
        return Canvas(width: source.width, height: source.height,
                      frameTicks: max(Canvas.minimumOutputFrameTicks, source.frameTicks))
    }

    public mutating func setCustomCanvas(_ canvas: Canvas?) {
        let previous = renderCanvas
        customCanvas = canvas
        let next = renderCanvas
        if previous.width != next.width || previous.height != next.height {
            resizeSpeechCaptions(from: previous, to: next)
        }
        let grid = frameGrid
        guard grid.frameTicks != previous.frameTicks else { return }
        for track in tracks.indices {
            for index in tracks[track].placements.indices {
                tracks[track].placements[index].alignPictureKeys(to: grid)
            }
        }
    }

    @discardableResult
    public mutating func append(_ media: Media) -> UUID {
        if media.kind == .audio {
            if audioTracks.isEmpty { audioTracks.append(TimelineTrack(sourceVideoTrackID: tracks[primaryIndex].id)) }
            let position = frameGrid.atOrAfter(audioTracks[0].end)
            return place(media, on: 0, at: position).id
        }
        if media.kind == .text {
            if tracks.first?.kind != .text { tracks.insert(TimelineTrack(isText: true), at: 0) }
            return place(media, on: 0, at: frameGrid.atOrAfter(tracks[0].end)).id
        }
        let index = primaryIndex
        let position = frameGrid.atOrAfter(tracks[index].end)
        return place(media, on: index, at: position).id
    }

    public func insertionPlacement(for drop: TimelineDrop, media: Media,
                                   snapping: TimelineSnapping? = nil) -> TimelinePlacement? {
        let grid = duration == 0 ? (customCanvas ?? automaticCanvas(for: media)).frameGrid : frameGrid
        return insertionPlacement(for: drop, duration: media.duration, kind: media.kind.trackKind,
                                  snapping: snapping, grid: grid)
    }

    public func insertionPlacement(for drop: TimelineDrop, duration: Int64,
                                   snapping: TimelineSnapping? = nil) -> TimelinePlacement? {
        insertionPlacement(for: drop, duration: duration, kind: .video, snapping: snapping, grid: frameGrid)
    }

    private func insertionPlacement(for drop: TimelineDrop, duration: Int64, kind: TimelineTrack.Kind,
                                    snapping: TimelineSnapping?, grid: FrameGrid, honorPosition: Bool = false) -> TimelinePlacement? {
        let all = allTracks
        let isAudio = kind == .audio
        let lanes = isAudio ? audioTracks : tracks
        guard let index = destinationIndex(drop.destination, kind: kind, in: lanes) else { return nil }
        let rank = (isAudio ? tracks.count : 0) + index
        switch drop.destination {
        case .newTrack:
            return placement(near: drop.position, duration: duration, below: all[rank...],
                             snapping: snapping, grid: grid) { $0 }
        case .track:
            let track = lanes[index]
            if !honorPosition && kind == .video && snapping == nil && tracks.count == 1 {
                return TimelinePlacement(position: grid.atOrAfter(track.end), guide: nil)
            }
            return placement(near: drop.position, duration: duration, below: all.dropFirst(rank + 1),
                             snapping: snapping, grid: grid) {
                firstFreePosition(in: track, startingAt: $0, duration: duration, grid: grid)
            }
        }
    }

    @discardableResult
    public mutating func insert(_ media: [Media], at drop: TimelineDrop, snapping: TimelineSnapping? = nil) -> PlacedClip? {
        insert(media, excerpt: nil, at: drop, snapping: snapping)
    }

    package mutating func insertExcerpt(_ asset: Media, sourceOffset: Int64, duration: Int64, includeAudio: Bool = true,
                                        at drop: TimelineDrop) -> PlacedClip? {
        guard sourceOffset >= 0, duration > 0, sourceOffset <= asset.duration, duration <= asset.duration - sourceOffset else {
            return nil
        }
        return insert([asset], excerpt: sourceOffset..<(sourceOffset + duration), at: drop, snapping: nil,
                      includeAudio: includeAudio)
    }

    private mutating func insert(_ media: [Media], excerpt: Range<Int64>?, at drop: TimelineDrop,
                                 snapping: TimelineSnapping?, includeAudio: Bool = true) -> PlacedClip? {
        guard let first = media.first, let last = media.last else { return nil }
        let kind = first.kind.trackKind
        let isAudio = kind == .audio
        guard media.allSatisfy({ $0.kind.trackKind == kind }),
              let index = destinationIndex(drop.destination, kind: kind, in: isAudio ? audioTracks : tracks) else { return nil }
        let grid = duration == 0 ? (customCanvas ?? automaticCanvas(for: first)).frameGrid : frameGrid
        let span = excerpt.map { $0.upperBound - $0.lowerBound }
            ?? media.dropLast().reduce(last.duration) { $0 + grid.atOrAfter($1.duration) }
        guard span > 0, let plan = insertionPlacement(for: drop, duration: span, kind: kind,
                                                       snapping: snapping, grid: grid, honorPosition: excerpt != nil) else { return nil }
        var position = plan.position
        if case .newTrack = drop.destination {
            if isAudio {
                audioTracks.insert(TimelineTrack(sourceVideoTrackID: tracks[primaryIndex].id), at: index)
            } else {
                tracks.insert(TimelineTrack(isText: kind == .text), at: index)
            }
        }

        var placed: PlacedClip?
        for media in media {
            placed = place(media, on: index, at: position, excerpt: excerpt, includeAudio: includeAudio)
            position = grid.atOrAfter(position + media.duration)
        }
        return placed
    }

    package mutating func addRecording(_ audio: Media, at time: Int64) -> PlacedClip? {
        guard audio.kind == .audio, audio.duration > 0 else { return nil }
        let position = frameGrid.nearest(to: time)
        let lane = audioTracks.first { track in
            track.placements.allSatisfy { $0.end <= position || $0.position >= position + audio.duration }
        }
        let destination: TimelineDrop.Destination = lane.map { .track($0.id) } ?? .newTrack(before: nil)
        return insert([audio], at: TimelineDrop(destination: destination, position: position))
    }

    public mutating func addText(at time: Int64) -> PlacedClip {
        let position = frameGrid.nearest(to: time)
        let length = frameGrid.atOrAfter(Int64(EditTime.scale) * 3)
        let source = Media(url: nil, start: 0, duration: length, canvas: .standard, hasAudio: false, kind: .text)
        let first = tracks[0]
        let fitsTitleTrack = first.kind == .text && first.placements.allSatisfy {
            $0.end <= position || $0.position >= position + length
        }
        if !fitsTitleTrack { tracks.insert(TimelineTrack(isText: true), at: 0) }
        return place(source, on: 0, at: position)
    }

    package var timelineSpeechAudio: TimelineSpeechAudio {
        TimelineSpeechAudio(duration: duration, audioTracks: playbackAudioTracks, library: media)
    }

    package mutating func addSpeechCaptions(_ alignment: SpeechAlignment, to audio: PlacedClip) throws -> (first: PlacedClip, count: Int) {
        guard audioTracks.contains(where: { $0.placements.contains(audio) }) else { throw SpeechAlignmentError.changedClip }
        return try addSpeechCaptions(alignment, covering: audio.position..<audio.end, source: audio)
    }

    package mutating func addSpeechCaptions(_ alignment: SpeechAlignment, to timeline: TimelineSpeechAudio) throws -> (first: PlacedClip, count: Int) {
        guard timeline == timelineSpeechAudio else { throw SpeechAlignmentError.changedTimelineAudio }
        return try addSpeechCaptions(alignment, covering: 0..<timeline.duration, source: nil)
    }

    private mutating func addSpeechCaptions(_ alignment: SpeechAlignment, covering range: Range<Int64>,
                                            source: PlacedClip?) throws -> (first: PlacedClip, count: Int) {
        let titles = makeSpeechCaptions(alignment, covering: range, source: source)
        let result = speechCaptionTrack(titles, over: tracks)
        guard let first = result.track.placements.first else { throw SpeechAlignmentError.noCompleteCaptions }
        media.append(contentsOf: result.media)
        tracks.insert(result.track, at: 0)
        return (first, titles.count)
    }

    private func makeSpeechCaptions(_ alignment: SpeechAlignment, covering range: Range<Int64>,
                                    source: PlacedClip?, holdTail: Bool = false, originalTime: ((Int64) -> Int64)? = nil) -> [PlacedClip] {
        let map = source?.clip.timeMap
        func sourceTime(_ tick: Int64) -> Int64 {
            if let originalTime { return originalTime(tick) }
            guard let source, let map else { return tick }
            return source.clip.start + map.sourceOffset(at: Double(tick))
        }
        let grid = frameGrid
        let preset = TextStyle.speechCaptionPreset(for: renderCanvas)
        var titles: [PlacedClip] = []
        var captions = alignment.captions(readable: true)
        let firstFrame = grid.atOrBefore(range.lowerBound)
        let lastFrameEnd = max(grid.atOrAfter(range.upperBound), firstFrame + grid.frameTicks)
        let frames = Int((lastFrameEnd - firstFrame) / grid.frameTicks)
        if captions.count > frames {
            for extra in captions[frames...] { captions[frames - 1].appendCue(extra) }
            captions.removeSubrange(frames...)
        }
        for (index, caption) in captions.enumerated() {
            guard let first = caption.units.first, let last = caption.units.last else { continue }
            // Reserve one frame for each remaining cue, including single-character utterances
            // whose two acoustic edges round to the same frame.
            let latestEnd = lastFrameEnd - Int64(captions.count - index - 1) * grid.frameTicks
            let desiredStart = max(grid.nearest(to: range.lowerBound + first.time.lowerBound), titles.last?.end ?? firstFrame)
            let start = min(desiredStart, latestEnd - grid.frameTicks)
            let wordEnd = grid.nearest(to: range.lowerBound + last.time.upperBound)
            let holdsCut = holdTail && index == captions.count - 1 && latestEnd - wordEnd <= SpeechPauseMap.tail + grid.frameTicks
            let end = holdsCut ? latestEnd : min(latestEnd, max(start + grid.frameTicks, wordEnd))
            let duration = end - start
            let unitTimes = caption.units.map { unit in
                CaptionTiming.Unit(
                    characterOffset: unit.offset, spoken: unit.spoken,
                    sourceStart: sourceTime(unit.time.lowerBound),
                    sourceEnd: sourceTime(unit.time.upperBound),
                    start: range.lowerBound + unit.time.lowerBound - start,
                    end: range.lowerBound + unit.time.upperBound - start
                )
            }
            var clip = Clip(mediaID: UUID(), start: 0, duration: duration)
            var style = preset
            style.content = caption.text
            style.captionTiming = CaptionTiming(text: caption.text, audioMediaID: source?.clip.mediaID,
                                                audioClipID: source?.id, manuscript: caption.manuscript, estimated: true, units: unitTimes)
            clip.textStyle = style
            titles.append(PlacedClip(clip: clip, position: start))
        }
        return titles
    }

    /// Lay out a whole generated track on the edited timeline, including joins between kept takes.
    private func speechCaptionTrack(_ cues: [PlacedClip], over picture: [TimelineTrack]) -> (track: TimelineTrack, media: [Media]) {
        let grid = frameGrid
        let placeholders = Set(media.lazy.filter { $0.kind == .aiPlaceholder }.map(\.id))
        let cuts = Set(picture.filter { $0.kind == .video }.flatMap { track in
            track.placements.filter { !placeholders.contains($0.clip.mediaID) }
                .flatMap { [grid.nearest(to: $0.position), grid.nearest(to: $0.end)] }
        }).sorted()
        var titles = cues
        var cutIndex = cuts.startIndex
        for i in titles.indices.dropFirst() {
            let left = titles[i - 1], right = titles[i]
            guard let tail = left.clip.textStyle?.captionTiming?.units.last,
                  let head = right.clip.textStyle?.captionTiming?.units.first else { continue }
            let spokenEnd = left.position + tail.end
            let spokenStart = right.position + head.start
            let pause = spokenStart - spokenEnd
            guard pause > 0, pause <= Int64(EditTime.scale) else { continue }

            // A smart cut can already hold the last word to the shot boundary. Use the
            // measured word ending to find the middle, independent of that display hold.
            let earliest = max(left.position + grid.frameTicks, min(left.end, grid.nearest(to: spokenEnd)))
            guard earliest < right.position else { continue }
            let middle = spokenEnd + pause / 2
            while cutIndex < cuts.count && cuts[cutIndex] < earliest { cutIndex += 1 }
            var nearestCut: Int64?
            while cutIndex < cuts.count && cuts[cutIndex] <= right.position {
                let cut = cuts[cutIndex]
                if nearestCut.map({ abs(cut - middle) < abs($0 - middle) }) ?? true { nearestCut = cut }
                cutIndex += 1
            }
            let join = nearestCut ?? min(right.position, max(earliest, grid.nearest(to: middle)))
            titles[i - 1].clip.duration = join - left.position
            if join < right.position {
                titles[i].clip.textStyle?.captionTiming?.shiftLocalTimes(by: right.position - join)
                titles[i].clip.duration = right.end - join
                titles[i].position = join
            }
        }
        let sources = titles.map {
            Media(id: $0.clip.mediaID, url: nil, start: 0, duration: $0.clip.duration, canvas: .standard, hasAudio: false, kind: .text)
        }
        return (TimelineTrack(isText: true, placements: titles), sources)
    }

    private mutating func placeGeneratedSounds(of video: Media, for owner: UUID, at position: Int64, excerpt: Range<Int64>, reusable: Set<UUID> = []) {
        guard let cues = video.generatedSounds else { return }
        let grid = frameGrid
        for cue in cues where cue.asset.kind == .audio && cue.offsetTicks >= 0 && cue.offsetTicks < excerpt.upperBound {
            let start = max(excerpt.lowerBound, cue.offsetTicks)
            let skipped = start - cue.offsetTicks
            let duration = min(cue.asset.duration - skipped, excerpt.upperBound - start)
            guard duration > 0 else { continue }
            let time = grid.nearest(to: position + start - excerpt.lowerBound)
            let length = min(duration, position + (excerpt.upperBound - excerpt.lowerBound) - time)
            guard length > 0 else { continue }
            if !media.contains(where: { $0.id == cue.asset.id }) {
                media.append(cue.asset)
                hiddenLibraryMediaIDs.insert(cue.asset.id)
            }
            var clip = Clip(mediaID: cue.asset.id, start: cue.asset.start + skipped, duration: length)
            clip.soundOwnerID = owner
            let placement = PlacedClip(clip: clip, position: time)
            let lane = audioTracks.firstIndex { track in
                (!track.placements.isEmpty || reusable.contains(track.id)) && track.placements.allSatisfy { $0.clip.soundOwnerID != nil || soundEffectIDs.contains($0.clip.mediaID) } &&
                    track.placements.allSatisfy { $0.end <= time || $0.position >= placement.end }
            }
            if let lane { insertPlacement(placement, into: &audioTracks[lane]) }
            else { audioTracks.append(TimelineTrack(sourceVideoTrackID: tracks[primaryIndex].id, placements: [placement])) }
        }
    }

    private mutating func place(_ source: Media, on index: Int, at position: Int64, excerpt: Range<Int64>? = nil,
                                includeAudio: Bool = true) -> PlacedClip {
        if !media.contains(where: { $0.id == source.id }) { media.append(source) }
        if canvas == nil || duration == 0 { canvas = automaticCanvas(for: source) }
        var clip = Clip(mediaID: source.id, start: source.start + (excerpt?.lowerBound ?? 0),
                        duration: excerpt.map { $0.upperBound - $0.lowerBound } ?? source.duration)
        if source.kind == .text { clip.textStyle = TextStyle() }
        let splitAudio = source.kind == .video && source.hasAudio && includeAudio && !source.isCompound
        if splitAudio { clip.audioVideoLink = clip.id }
        if source.isCompound && source.hasAudio && includeAudio { clip.embeddedAudio = true }
        let placement = PlacedClip(clip: clip, position: position)
        if source.kind == .audio {
            insertPlacement(placement, into: &audioTracks[index])
            return placement
        }
        let videoTrackID = tracks[index].id
        insertPlacement(placement, into: &tracks[index])
        if splitAudio {
            let lane = audioTracks.firstIndex { audio in
                audio.sourceVideoTrackID == videoTrackID && audio.placements.allSatisfy {
                    $0.end <= placement.position || $0.position >= placement.end
                }
            }
            var audio = placement
            audio.clip.id = UUID()
            if let lane {
                insertPlacement(audio, into: &audioTracks[lane])
            } else {
                audioTracks.append(TimelineTrack(sourceVideoTrackID: videoTrackID, placements: [audio]))
            }
        }
        if includeAudio {
            placeGeneratedSounds(of: source, for: clip.id, at: position, excerpt: excerpt ?? 0..<source.duration)
        }
        return placement
    }

    package mutating func duplicateVisualRange(from trackID: UUID, range: Range<Int64>, at position: Int64,
                                               above laneID: UUID?) -> [PlacedClip] {
        guard let source = tracks.first(where: { $0.id == trackID && $0.kind == .video }),
              !range.isEmpty, position >= 0,
              let index = tracks.firstIndex(where: { $0.id == (laneID ?? tracks[0].id) }) else { return [] }
        let stills = Set(media.lazy.filter { $0.kind.isStill }.map(\.id))
        let pieces = source.placements(intersecting: range.lowerBound...range.upperBound).compactMap { item -> PlacedClip? in
            let start = max(item.position, range.lowerBound), end = min(item.end, range.upperBound)
            guard start < end else { return nil }
            var part = item.speechSlice((start - item.position)..<(end - item.position),
                                        at: position + start - range.lowerBound, still: stills.contains(item.clip.mediaID))
            part.clip.audio = nil
            part.clip.audioVideoLink = nil
            part.alignPictureKeys(to: frameGrid)
            return part
        }
        if !pieces.isEmpty { tracks.insert(TimelineTrack(placements: pieces), at: index) }
        return pieces
    }

    package mutating func applyCirclePortraits(_ pieces: [CirclePortrait.Piece], layouts: [VideoAdjustments]) throws -> Bool {
        let lanes = Set(pieces.map(\.lane))
        guard !pieces.isEmpty, pieces.count == layouts.count,
              let top = tracks.firstIndex(where: { lanes.contains($0.id) }) else { throw AIVideoError.missingRange }
        var additions: [PlacedClip] = []
        var updates: [(UUID, VideoAdjustments)] = []
        let existing = tracks.flatMap(\.placements).filter { $0.clip.portraitOrigin != nil }
        for (piece, layout) in zip(pieces, layouts) {
            let origin = CirclePortrait.Origin(camera: piece.camera.id, background: piece.background.id)
            let start = piece.range.lowerBound - piece.camera.position, end = piece.range.upperBound - piece.camera.position
            var copy = piece.camera.speechSlice(start..<end, at: piece.range.lowerBound)
            copy.alignPictureKeys(to: frameGrid)
            var settings = layout
            if let original = copy.clip.videoAdjustments { settings.grade = original.grade }
            let matches = existing.filter { $0.clip.portraitOrigin == origin && ($0.position..<$0.end).overlaps(piece.range) }
            if let placed = matches.first {
                guard matches.count == 1, placed.position == copy.position, placed.end == copy.end,
                      placed.clip.mediaID == copy.clip.mediaID, placed.clip.start == copy.clip.start, placed.clip.speed == copy.clip.speed
                else { throw AIVideoError.worker("已有头像的剪点发生过修改，请先确认要覆盖的范围。") }
                if placed.clip.videoAdjustments != settings { updates.append((placed.id, settings)) }
            } else {
                copy.clip.audio = nil
                copy.clip.audioVideoLink = nil
                copy.clip.embeddedAudio = nil
                copy.clip.portraitOrigin = origin
                copy.clip.videoAdjustments = settings
                additions.append(copy)
            }
        }
        if !additions.isEmpty { tracks.insert(TimelineTrack(placements: additions), at: top) }
        for (id, settings) in updates { editVideo(id) { $0 = settings } }
        return !additions.isEmpty || !updates.isEmpty
    }

    public func splitPosition(for id: UUID, at position: Int64) -> Int64? {
        guard let placement = placements.first(where: { $0.id == id }) else { return nil }
        return splitPosition(of: placement, at: position)
    }

    private func splitPosition(of placement: PlacedClip, at position: Int64) -> Int64? {
        let boundary = frameGrid.nearest(to: position)
        let frame = renderCanvas.frameTicks
        guard boundary - placement.position >= frame, placement.end - boundary >= frame else { return nil }
        return boundary
    }

    /// A nil target set cuts across all tracks. A selected clip limits the cut only while the playhead is on it.
    public func splitTargets(at position: Int64, preferring selection: Set<UUID>) -> Set<UUID>? {
        guard !selection.isEmpty else { return nil }
        let playhead = frameGrid.nearest(to: position)
        let selectionContainsPlayhead = allTracks.contains { track in
            track.placements(intersecting: playhead...playhead).contains { selection.contains($0.id) && playhead < $0.end }
        }
        return selectionContainsPlayhead ? selection : nil
    }

    public func canSplit(at position: Int64, only ids: Set<UUID>? = nil) -> Bool {
        let boundary = frameGrid.nearest(to: position)
        return allTracks.contains { track in
            track.placements(intersecting: boundary...boundary).contains {
                (ids?.contains($0.id) ?? true) && splitPosition(of: $0, at: boundary) != nil
            }
        }
    }

    public mutating func split(at position: Int64, only ids: Set<UUID>? = nil) -> [UUID: UUID] {
        let candidates = placements.filter { (ids?.contains($0.id) ?? true) && splitPosition(of: $0, at: position) != nil }
        var tails: [UUID: UUID] = [:]
        for clip in candidates {
            tails[clip.id] = split(clip.id, at: position)
        }
        return tails
    }

    package func shorterSplitSelection(at position: Int64, tails: [UUID: UUID]) -> (anchor: UUID, ids: Set<UUID>)? {
        let boundary = frameGrid.nearest(to: position)
        let lanes = allTracks
        let pairs = lanes.compactMap { track -> (left: PlacedClip, right: PlacedClip, primary: Int)? in
            let clips = track.placements(intersecting: boundary...boundary)
            guard let left = clips.first, let right = clips.last, tails[left.id] == right.id else { return nil }
            return (left, right, track.isPrimary ? 1 : 0)
        }
        guard let longest = pairs.max(by: {
            ($0.right.end - $0.left.position, $0.primary) < ($1.right.end - $1.left.position, $1.primary)
        }) else { return nil }
        let anchor = longest.left.clip.duration <= longest.right.clip.duration ? longest.left : longest.right
        let range = anchor.position...anchor.end
        let ids = Set(lanes.flatMap { track in
            track.placements(intersecting: range).compactMap { clip in
                clip.position >= range.lowerBound && clip.end <= range.upperBound ? clip.id : nil
            }
        })
        return (anchor.id, ids)
    }

    @discardableResult
    public mutating func split(_ id: UUID, at position: Int64) -> UUID? {
        guard let boundary = splitPosition(for: id, at: position) else { return nil }
        let stillSources = Set(media.filter { $0.kind.isStill }.map(\.id))
        return editTrack(containing: id) { track, index in
            let original = track.placements[index]
            let offset = boundary - original.position
            let still = stillSources.contains(original.clip.mediaID)
            let sourceOffset: Int64
            if let speed = original.clip.speed {
                guard speed.sourceDuration >= 2 else { return nil }
                sourceOffset = max(1, min(speed.sourceDuration - 1, original.clip.timeMap.sourceOffset(at: Double(offset))))
            } else {
                sourceOffset = still ? 0 : offset
            }
            let sourceStart = original.clip.start + sourceOffset
            var clip = Clip(mediaID: original.clip.mediaID, start: sourceStart,
                            duration: original.clip.duration - offset)
            clip.textStyle = original.clip.textStyle
            clip.embeddedAudio = original.clip.embeddedAudio
            clip.pitchFollowsSpeed = original.clip.pitchFollowsSpeed
            clip.aiPrompt = original.clip.aiPrompt
            clip.audioVideoLink = original.clip.audioVideoLink
            if let speed = original.clip.speed {
                let (left, right) = speed.split(at: sourceOffset)
                track.placements[index].clip.speed = left
                clip.speed = right
            }
            if let audio = original.clip.audio {
                let (left, right) = audio.split(at: offset)
                track.placements[index].clip.audio = left
                clip.audio = right
            }
            if let adjustments = original.clip.videoAdjustments {
                let (left, right) = adjustments.split(at: offset)
                track.placements[index].clip.videoAdjustments = left
                clip.videoAdjustments = right
            }
            track.placements[index].clip.duration = offset
            track.placements.insert(PlacedClip(clip: clip, position: boundary), at: index + 1)
            return clip.id
        }
    }

    /// Visit each affected lane once, keeping the other clips and their source timing intact.
    package mutating func editInspectorClips(_ selection: InspectorSelection,
                                             _ edit: (inout Clip, PlacedClip) -> Void) -> Bool {
        var changed = false
        func apply(to lanes: inout [TimelineTrack]) {
            for lane in lanes.indices where lanes[lane].kind == selection.kind {
                for index in lanes[lane].placements.indices {
                    let placement = lanes[lane].placements[index]
                    guard selection.ids.contains(placement.id) else { continue }
                    var clip = placement.clip
                    edit(&clip, placement)
                    guard clip != placement.clip else { continue }
                    lanes[lane].placements[index].clip = clip
                    changed = true
                }
            }
        }
        if selection.kind == .audio { apply(to: &audioTracks) } else { apply(to: &tracks) }
        return changed
    }

    @discardableResult
    public mutating func editVideo(_ id: UUID, _ edit: (inout VideoAdjustments) -> Void) -> Bool {
        guard let track = tracks.firstIndex(where: { $0.placements.contains { $0.id == id } }),
              let index = tracks[track].placements.firstIndex(where: { $0.id == id }),
              tracks[track].placements[index].clip.textStyle == nil else { return false }
        return tracks[track].placements[index].clip.updatePicture(edit)
    }

    @discardableResult
    public mutating func editText(_ id: UUID, _ edit: (inout TextStyle) -> Void) -> Bool {
        editText(id, syncingSpeechCaptions: false, edit)
    }

    @discardableResult
    package mutating func editText(_ id: UUID, syncingSpeechCaptions: Bool, _ edit: (inout TextStyle) -> Void) -> Bool {
        let change = editTrack(containing: id) { track, index -> (before: TextStyle, after: TextStyle)? in
            guard let original = track.placements[index].clip.textStyle else { return nil }
            var style = original
            edit(&style)
            style.fontSize = min(1000, max(6, style.fontSize))
            guard style != original else { return nil }
            track.placements[index].clip.textStyle = style
            return (original, style)
        }
        guard let change else { return false }
        if syncingSpeechCaptions, change.before.isSpeechCaption {
            for lane in tracks.indices where tracks[lane].kind == .text {
                for index in tracks[lane].placements.indices {
                    let clip = tracks[lane].placements[index]
                    guard clip.id != id, clip.clip.textStyle?.isSpeechCaption == true else { continue }
                    tracks[lane].placements[index].clip.textStyle?.applyFormattingChanges(from: change.before, to: change.after)
                }
            }
        }
        return true
    }

    @discardableResult
    package mutating func setChangesPitch(_ enabled: Bool, for id: UUID) -> Bool {
        editTrack(containing: id) { track, index in
            guard track.placements[index].clip.changesPitch != enabled else { return false }
            track.placements[index].clip.pitchFollowsSpeed = enabled ? true : nil
            return true
        } ?? false
    }

    @discardableResult
    public mutating func editSpeed(_ id: UUID, _ edit: (inout ClipSpeed) -> Void) -> Bool {
        let timed = Set(media.lazy.filter { !$0.kind.isStill }.map(\.id))
        let grid = frameGrid
        return editTrack(containing: id) { track, index -> Bool? in
            let original = track.placements[index].clip
            guard timed.contains(original.mediaID) else { return nil }
            let before = original.speed ?? ClipSpeed(sourceDuration: original.duration)
            var speed = before
            edit(&speed)
            guard speed != before else { return nil }
            // Adding a point on a constant curve should leave the clip in place.
            let beforeDuration = ClipTimeMap(sourceDuration: before.sourceDuration, speed: before).duration
            let naturalDuration = ClipTimeMap(sourceDuration: speed.sourceDuration, speed: speed).duration
            let duration = naturalDuration == beforeDuration ? original.duration : max(grid.frameTicks, naturalDuration)
            track.placements[index].clip.speed = speed.rate.keys.isEmpty && speed.value(at: 0) == 1
                && duration == speed.sourceDuration ? nil : speed
            track.placements[index].clip.duration = duration
            track.placements[index].clip.audio?.resizeTrailing(from: original.duration, to: duration)
            var end = track.placements[index].end
            for following in (index + 1)..<track.placements.count {
                guard track.placements[following].position < end else { break }
                track.placements[following].position = grid.atOrAfter(end)
                track.placements[following].alignPictureKeys(to: grid)
                end = track.placements[following].end
            }
            return true
        } ?? false
    }

    @discardableResult
    public mutating func editAudio(_ id: UUID, _ edit: (inout ClipAudio) -> Void) -> Bool {
        editTrack(containing: id) { track, index -> Bool? in
            guard track.isAudio else { return nil }
            return track.placements[index].clip.updateAudio(edit)
        } ?? false
    }

    public func copyClips(_ ids: Set<UUID>) -> TimelineClipboard? {
        guard !ids.isEmpty else { return nil }
        let copiedTracks = allTracks.compactMap { track -> TimelineTrack? in
            var copy = track
            copy.placements = track.placements.filter { ids.contains($0.id) }
            return copy.placements.isEmpty ? nil : copy
        }
        let sources = Set(copiedTracks.flatMap { $0.placements.map(\.clip.mediaID) })
        guard !sources.isEmpty else { return nil }
        return TimelineClipboard(tracks: copiedTracks, media: media.filter { sources.contains($0.id) })
    }

    public mutating func paste(_ clipboard: TimelineClipboard, at position: Int64) -> [PlacedClip] {
        let originals = clipboard.tracks.flatMap(\.placements)
        guard let origin = originals.map(\.position).min(), origin >= 0,
              let first = originals.first(where: { $0.position == origin }) else { return [] }
        let sources = Set(clipboard.media.map(\.id))
        // Keep headroom for frame rounding and offsets when decoding clipboard data from another process.
        let limit = Int64.max / 4
        guard duration <= limit, clipboard.media.allSatisfy({ source in
            media.first(where: { $0.id == source.id }).map { $0 == source } ?? true
        }), originals.allSatisfy({
            sources.contains($0.clip.mediaID) && (1...limit).contains($0.clip.duration)
                && (0...limit).contains($0.position) && (0...limit).contains($0.clip.start)
        }), (0...limit).contains(position),
              clipboard.tracks.filter(\.isPrimary).count <= 1,
              Set(clipboard.tracks.map(\.id)).count == clipboard.tracks.count else { return [] }

        let firstSource = clipboard.media.first { $0.id == first.clip.mediaID }
        let automatic = duration == 0 ? firstSource.map { automaticCanvas(for: $0) } : canvas
        let grid = (customCanvas ?? automatic ?? .standard).frameGrid
        guard (1...limit).contains(grid.frameTicks) else { return [] }
        let start = grid.nearest(to: position)
        var copiedLanes = separatingTextTracks(clipboard.tracks, media: clipboard.media).filter { !$0.placements.isEmpty }
        var owners: [UUID: UUID] = [:]
        for lane in copiedLanes where !lane.isAudio {
            for item in lane.placements { owners[item.id] = UUID() }
        }
        var newLinks: [UUID: UUID] = [:]
        for lane in copiedLanes.indices {
            var end: Int64 = 0
            for index in copiedLanes[lane].placements.indices {
                var copy = copiedLanes[lane].placements[index]
                copy.clip.id = owners[copy.id] ?? UUID()
                copy.clip.soundOwnerID = copy.clip.soundOwnerID.flatMap { owners[$0] }
                if let link = copy.clip.audioVideoLink {
                    let replacement = newLinks[link] ?? UUID()
                    newLinks[link] = replacement
                    copy.clip.audioVideoLink = replacement
                }
                copy.position = max(grid.nearest(to: copy.position - origin), grid.atOrAfter(end))
                end = copy.end
                guard end <= limit else { return [] }
                copy.position += start
                copy.alignPictureKeys(to: grid)
                copiedLanes[lane].placements[index] = copy
            }
        }

        canvas = automatic
        let mainID = tracks[primaryIndex].id
        let visual = copiedLanes.filter { !$0.isAudio }
        let audio = copiedLanes.filter(\.isAudio)
        let videoIDs = pasteLanes(visual, into: &tracks) { TimelineTrack(isText: $0.kind == .text) }
        let existingVideoIDs = Set(tracks.map(\.id))
        pasteLanes(audio, into: &audioTracks) { lane in
            let sourceID = lane.sourceVideoTrackID.flatMap { videoIDs[$0] ?? (existingVideoIDs.contains($0) ? $0 : nil) }
            return TimelineTrack(sourceVideoTrackID: sourceID ?? mainID)
        }
        var known = Set(media.map(\.id))
        media.append(contentsOf: clipboard.media.filter { known.insert($0.id).inserted })
        return copiedLanes.flatMap(\.placements)
    }

    public func movePlacement(for id: UUID, to position: Int64, snapping: TimelineSnapping? = nil) -> TimelinePlacement? {
        guard let track = track(for: id) else { return nil }
        return movePlacement(for: id, to: TimelineDrop(destination: .track(track.id), position: position), snapping: snapping)
    }

    public func movePlacement(for id: UUID, to drop: TimelineDrop, snapping: TimelineSnapping? = nil) -> TimelinePlacement? {
        guard let source = track(for: id),
              let clip = source.placements.first(where: { $0.id == id }) else { return nil }
        let lanes = source.isAudio ? audioTracks : tracks
        guard let index = destinationIndex(drop.destination, kind: source.kind, in: lanes) else { return nil }
        let lowerIndex = (source.isAudio ? tracks.count : 0) + index
        let grid = frameGrid
        switch drop.destination {
        case .track:
            return placement(near: drop.position, duration: clip.clip.duration, below: allTracks.dropFirst(lowerIndex + 1),
                             snapping: snapping, grid: grid, ignoring: [id]) {
                firstFreePosition(in: lanes[index], startingAt: $0, duration: clip.clip.duration, grid: grid, ignoring: id)
            }
        case .newTrack:
            return placement(near: drop.position, duration: clip.clip.duration, below: allTracks.dropFirst(lowerIndex),
                             snapping: snapping, grid: grid, ignoring: [id]) { $0 }
        }
    }

    @discardableResult
    public mutating func move(_ id: UUID, to position: Int64, snapping: TimelineSnapping? = nil) -> PlacedClip? {
        guard let track = track(for: id) else { return nil }
        return move(id, to: TimelineDrop(destination: .track(track.id), position: position), snapping: snapping)
    }

    @discardableResult
    public mutating func move(_ id: UUID, to drop: TimelineDrop, snapping: TimelineSnapping? = nil) -> PlacedClip? {
        guard let source = track(for: id),
              let original = source.placements.first(where: { $0.id == id }),
              let index = destinationIndex(drop.destination, kind: source.kind, in: source.isAudio ? audioTracks : tracks),
              let plan = movePlacement(for: id, to: drop, snapping: snapping),
              drop.destination != .track(source.id) || plan.position != original.position else { return nil }
        let grid = frameGrid
        guard var moved = editTrack(containing: id, { track, index in track.placements.remove(at: index) }) else { return nil }
        moved.position = plan.position
        moved.alignPictureKeys(to: grid)
        if let videoID = source.sourceVideoTrackID {
            insertMovedClip(moved, at: index, destination: drop.destination, in: &audioTracks, audioSource: videoID)
        } else {
            insertMovedClip(moved, at: index, destination: drop.destination, in: &tracks, isText: source.kind == .text)
        }
        clearEmptyTracks()
        return moved
    }

    public func trimPlacement(for id: UUID, edge: TimelineClipEdge, to position: Int64,
                              snapping: TimelineSnapping? = nil) -> TimelinePlacement? {
        guard let track = track(for: id),
              let index = track.placements.firstIndex(where: { $0.id == id }),
              let bounds = trimBounds(in: track, at: index, edge: edge) else { return nil }
        let current = track.placements[index].time(of: edge)
        if position <= bounds.lowerBound || position >= bounds.upperBound || position == current {
            return TimelinePlacement(position: min(bounds.upperBound, max(bounds.lowerBound, position)), guide: nil)
        }
        return placement(near: position, duration: 0, below: allTracks[...],
                         snapping: snapping, grid: frameGrid, ignoring: [id]) {
            min(bounds.upperBound, max(bounds.lowerBound, $0))
        }
    }

    private func trimBounds(in track: TimelineTrack, at index: Int, edge: TimelineClipEdge) -> ClosedRange<Int64>? {
        let item = track.placements[index]
        guard let source = media.first(where: { $0.id == item.clip.mediaID }) else { return nil }
        let offsets = item.sourceTrimOffsets(edge: edge, media: source, grid: frameGrid)
        let time = item.time(of: edge)
        var lower = time + offsets.lowerBound
        var upper = time + offsets.upperBound
        switch edge {
        case .leading:
            lower = max(lower, index > 0 ? track.placements[index - 1].end : 0)
        case .trailing:
            if index + 1 < track.placements.count { upper = min(upper, track.placements[index + 1].position) }
        }
        return lower <= upper ? lower...upper : nil
    }

    @discardableResult
    public mutating func trim(_ id: UUID, edge: TimelineClipEdge, to position: Int64,
                              snapping: TimelineSnapping? = nil) -> PlacedClip? {
        guard let plan = trimPlacement(for: id, edge: edge, to: position, snapping: snapping) else { return nil }
        let stillSources = Set(media.filter { $0.kind.isStill }.map(\.id))
        return editTrack(containing: id) { track, index in
            let delta = plan.position - track.placements[index].time(of: edge)
            guard delta != 0 else { return nil }
            track.placements[index].apply(offset: delta, to: edge,
                                          still: stillSources.contains(track.placements[index].clip.mediaID))
            return track.placements[index]
        }
    }

    package func boundaryPlacement(_ edit: TimelineBoundaryEdit, offset: Int64,
                                   snapping: TimelineSnapping?) -> TimelineGroupPlacement {
        let grid = frameGrid
        let origin = grid.nearest(to: edit.origin)
        let lower = -grid.atOrBefore(-edit.limits.lowerBound)
        let upper = grid.atOrBefore(edit.limits.upperBound)
        let requested = origin + offset
        if edit.gesture.stopsAtGap, offset <= lower || offset >= upper {
            // Give contact priority over a held snap on either side of the clip.
            let delta = min(upper, max(lower, offset))
            return TimelineGroupPlacement(anchor: .init(position: origin + delta, guide: nil), offset: delta)
        }
        // A ripple at the first frame can consume earlier source even when the pointer crosses time zero.
        if requested < 0 {
            let delta = max(lower, -grid.nearest(to: -offset))
            return TimelineGroupPlacement(anchor: .init(position: origin + delta, guide: nil), offset: delta)
        }
        let anchor = placement(near: requested, duration: 0, below: allTracks[...], snapping: snapping,
                               grid: grid, ignoring: edit.affectedIDs) {
            min(origin + upper, max(origin + lower, $0))
        }
        return TimelineGroupPlacement(anchor: anchor, offset: anchor.position - origin)
    }

    @discardableResult
    package mutating func editBoundary(_ gesture: TimelineBoundaryGesture, offset: Int64,
                                       snapping: TimelineSnapping? = nil) -> Bool {
        guard let edit = boundaryEdit(for: gesture) else { return false }
        let delta = boundaryPlacement(edit, offset: offset, snapping: snapping).offset
        guard delta != 0 else { return false }
        let shifts = edit.cumulativeShifts(for: delta)
        let stills = Set(media.lazy.filter { $0.kind.isStill }.map(\.id))
        func apply(to lanes: inout [TimelineTrack]) {
            for lane in lanes.indices {
                for index in lanes[lane].placements.indices {
                    var clip = lanes[lane].placements[index]
                    guard let change = edit.changes[clip.id] else { continue }
                    let start = edit.position(of: clip, change: change, offset: delta, shifts: shifts)
                    guard change.edge != nil || clip.position != start else { continue }
                    if let edge = change.edge {
                        let trim = edit.trimOffset(for: clip.id, offset: delta, shifts: shifts)
                        if trim != 0 { clip.apply(offset: trim, to: edge, still: stills.contains(clip.clip.mediaID)) }
                    }
                    clip.position = start
                    lanes[lane].placements[index] = clip
                }
            }
        }
        apply(to: &tracks)
        apply(to: &audioTracks)
        return true
    }

    package func groupTransfer(for ids: Set<UUID>, anchor: UUID, to destination: TimelineDrop.Destination) -> TimelineGroupTransfer? {
        guard ids.count > 1, ids.contains(anchor), let source = track(for: anchor),
              let grabbed = source.placements.first(where: { $0.id == anchor }), destination != .track(source.id) else { return nil }
        let stack = source.isAudio ? audioTracks : tracks
        guard let targetIndex = destinationIndex(destination, kind: source.kind, in: stack) else { return nil }
        let compatible = stack.filter { $0.kind == source.kind }
        guard let origin = compatible.firstIndex(where: { $0.id == source.id }) else { return nil }
        let target = stack.prefix(targetIndex).filter { $0.kind == source.kind }.count
        var slots = compatible.map { TimelineDrop.Destination.track($0.id) }
        var snapLane = (source.isAudio ? tracks.count : 0) + targetIndex
        if case .newTrack = destination { slots.insert(destination, at: target) } else { snapLane += 1 }
        let trackByID = Dictionary(uniqueKeysWithValues: allTracks.map { ($0.id, $0) })
        var lanes: [TimelineGroupTransfer.Lane] = []
        for lane in allTracks {
            let clips = lane.placements.filter { ids.contains($0.id) }
            guard !clips.isEmpty else { continue }
            var drop = TimelineDrop.Destination.track(lane.id)
            if let index = compatible.firstIndex(where: { $0.id == lane.id }) {
                let next = target + index - origin
                if slots.indices.contains(next) { drop = slots[next] }
                else if next < 0 { drop = .newTrack(before: stack.first?.id) }
                else { drop = .newTrack(before: nil) }
            }
            let receiving: TimelineTrack?
            if case .track(let id) = drop { receiving = trackByID[id] } else { receiving = nil }
            lanes.append(.init(source: lane, destination: drop, clips: clips, receiving: receiving))
        }
        guard lanes.reduce(0, { $0 + $1.clips.count }) == ids.count,
              let earliest = lanes.compactMap({ $0.clips.first?.position }).min() else { return nil }
        return TimelineGroupTransfer(lanes: lanes, ids: ids, anchor: grabbed, earliest: earliest, snapLane: snapLane)
    }

    package func groupPlacement(_ transfer: TimelineGroupTransfer, offset: Int64,
                                snapping: TimelineSnapping?) -> TimelineGroupPlacement {
        let grid = frameGrid
        let origin = grid.nearest(to: transfer.anchor.position)
        func firstFree(_ requested: Int64) -> Int64 {
            var start = max(requested, origin - grid.atOrBefore(transfer.earliest))
            while true {
                var next = start
                for lane in transfer.lanes {
                    guard let receiving = lane.receiving else { continue }
                    for clip in lane.clips {
                        let position = clip.position + (start - origin)
                        let end = position + clip.clip.duration
                        for blocker in receiving.placements(intersecting: position...end)
                            where !transfer.ids.contains(blocker.id) && blocker.position < end && blocker.end > position {
                            next = max(next, grid.atOrAfter(origin + blocker.end - clip.position))
                        }
                    }
                }
                if next == start { return start }
                start = next
            }
        }
        let requested = origin + offset
        let plan = placement(near: requested, duration: transfer.anchor.clip.duration,
                             below: allTracks.dropFirst(transfer.snapLane),
                             snapping: grid.nearest(to: requested) == origin ? nil : snapping,
                             grid: grid, ignoring: transfer.ids, firstFree: firstFree)
        return TimelineGroupPlacement(anchor: plan, offset: plan.position - origin)
    }

    @discardableResult
    package mutating func moveGroup(_ ids: Set<UUID>, anchor: UUID, to destination: TimelineDrop.Destination,
                                    offset: Int64, snapping: TimelineSnapping? = nil) -> Bool {
        guard let transfer = groupTransfer(for: ids, anchor: anchor, to: destination) else { return false }
        let delta = groupPlacement(transfer, offset: offset, snapping: snapping).offset
        let grid = frameGrid
        // Remove the whole group first: a destination may also be another member's source.
        func apply(to tracks: inout [TimelineTrack], audio: Bool) {
            let routes = transfer.lanes.filter { $0.source.isAudio == audio }
            guard !routes.isEmpty else { return }
            for route in routes {
                if let i = tracks.firstIndex(where: { $0.id == route.source.id }) {
                    tracks[i].placements.removeAll { ids.contains($0.id) }
                }
            }
            for route in routes {
                let moved = route.clips.map { original in
                    var clip = original
                    clip.position += delta
                    if delta != 0 { clip.alignPictureKeys(to: grid) }
                    return clip
                }
                switch route.destination {
                case .track(let id):
                    let i = tracks.firstIndex { $0.id == id }!
                    tracks[i].placements.append(contentsOf: moved)
                    tracks[i].placements.sort { $0.position < $1.position }
                case .newTrack(let before):
                    let i = before.flatMap { id in tracks.firstIndex { $0.id == id } } ?? tracks.endIndex
                    tracks.insert(TimelineTrack(sourceVideoTrackID: route.source.sourceVideoTrackID,
                                                isText: route.source.kind == .text, placements: moved), at: i)
                }
            }
        }
        apply(to: &tracks, audio: false)
        apply(to: &audioTracks, audio: true)
        clearEmptyTracks()
        return true
    }

    public func groupPlacement(for ids: Set<UUID>, anchor: UUID, offset: Int64, edge: TimelineClipEdge? = nil,
                               snapping: TimelineSnapping? = nil) -> TimelineGroupPlacement? {
        guard let limits = groupLimits(for: ids, anchor: anchor, edge: edge) else { return nil }
        return groupPlacement(limits, ignoring: ids, offset: offset, snapping: snapping)
    }

    package func groupLimits(for ids: Set<UUID>, anchor: UUID, edge: TimelineClipEdge?) -> TimelineGroupLimits? {
        guard ids.count > 1, ids.contains(anchor) else { return nil }
        let lanes = allTracks
        var anchorClip: PlacedClip?
        var anchorIndex = 0
        var matched = 0
        var lower = Int64.min
        var upper = Int64.max
        for (laneIndex, track) in lanes.enumerated() {
            var previousEnd: Int64 = 0
            var selectedEnd: Int64?
            for (index, clip) in track.placements.enumerated() {
                guard ids.contains(clip.id) else {
                    if edge == nil, let selectedEnd { upper = min(upper, clip.position - selectedEnd) }
                    selectedEnd = nil
                    previousEnd = clip.end
                    continue
                }
                matched += 1
                if clip.id == anchor {
                    anchorClip = clip
                    anchorIndex = laneIndex
                }
                if let edge {
                    guard let limits = trimBounds(in: track, at: index, edge: edge) else { return nil }
                    let time = clip.time(of: edge)
                    lower = max(lower, limits.lowerBound - time)
                    upper = min(upper, limits.upperBound - time)
                } else {
                    lower = max(lower, previousEnd - clip.position)
                    selectedEnd = clip.end
                }
            }
        }
        guard let anchorClip, matched == ids.count, lower <= 0, upper >= 0 else { return nil }

        let grid = frameGrid
        let origin = grid.nearest(to: edge.map { anchorClip.time(of: $0) } ?? anchorClip.position)
        // Round the shared delta so original spacing and fractional source boundaries stay intact.
        let first = origin - grid.atOrBefore(-lower)
        let last = origin + min(grid.atOrBefore(upper), Int64.max - origin)
        return TimelineGroupLimits(origin: origin, bounds: first...last, duration: edge == nil ? anchorClip.clip.duration : 0,
                                   firstSnapLane: edge == nil ? anchorIndex + 1 : 0)
    }

    package func groupPlacement(_ limits: TimelineGroupLimits, ignoring ids: Set<UUID>, offset: Int64,
                                snapping: TimelineSnapping?) -> TimelineGroupPlacement {
        let plan = placement(near: limits.origin + offset, duration: limits.duration,
                             below: allTracks.dropFirst(limits.firstSnapLane), snapping: snapping,
                             grid: frameGrid, ignoring: ids) { min(limits.bounds.upperBound, max(limits.bounds.lowerBound, $0)) }
        return TimelineGroupPlacement(anchor: plan, offset: plan.position - limits.origin)
    }

    @discardableResult
    public mutating func editGroup(_ ids: Set<UUID>, anchor: UUID, offset: Int64, edge: TimelineClipEdge? = nil,
                                   snapping: TimelineSnapping? = nil) -> Bool {
        guard let plan = groupPlacement(for: ids, anchor: anchor, offset: offset, edge: edge, snapping: snapping),
              plan.offset != 0 else { return false }
        let stillSources = Set(media.filter { $0.kind.isStill }.map(\.id))
        for index in tracks.indices { tracks[index].apply(offset: plan.offset, edge: edge, to: ids, stillSources: stillSources) }
        for index in audioTracks.indices { audioTracks[index].apply(offset: plan.offset, edge: edge, to: ids) }
        return true
    }

    public func playheadSnapPosition(near position: Int64, holding held: Int64?, tolerance: Int64,
                                     releaseTolerance: Int64, on track: TimelineTrack? = nil,
                                     visible: ClosedRange<Int64>? = nil, keyframes: [Int64] = []) -> Int64? {
        if let held, visible?.contains(held) != false,
           abs(position - held) <= max(tolerance, releaseTolerance) { return held }
        let lower = max(visible?.lowerBound ?? 0, position - tolerance)
        let upper = min(visible?.upperBound ?? Int64.max, position + tolerance)
        guard lower <= upper else { return nil }
        let window = lower...upper
        var closest: Int64?
        func consider(_ time: Int64) {
            guard window.contains(time) else { return }
            if let current = closest, (abs(position - current), current) <= (abs(position - time), time) { return }
            closest = time
        }
        for lane in track.map({ [$0] }) ?? allTracks {
            for clip in lane.placements(intersecting: window) {
                consider(clip.position)
                consider(clip.end)
            }
        }
        for time in keyframes { consider(time) }
        // Measure against the drawn edge, including fractional source tails. Quantize only the winner.
        return closest.map { frameGrid.nearest(to: $0) }
    }

    private func placement(near requested: Int64, duration: Int64, below tracks: ArraySlice<TimelineTrack>,
                           snapping: TimelineSnapping?, grid: FrameGrid, ignoring ignored: Set<UUID> = [],
                           firstFree: (Int64) -> Int64) -> TimelinePlacement {
        let position = max(0, requested)
        let frame = grid.nearest(to: position)
        guard let snapping else { return TimelinePlacement(position: firstFree(frame), guide: nil) }

        // A target stays engaged until the pointer moves farther away than the capture radius.
        if let held = snapping.held, held.guide != nil,
           held.position == grid.atOrBefore(held.position),
           abs(held.position - position) <= snapping.releaseTolerance, firstFree(held.position) == held.position {
            return held
        }

        var closest: TimelinePlacement?
        var distance = max(0, snapping.tolerance)
        func consider(_ guide: Int64, end: Bool = false) {
            let guide = grid.nearest(to: guide)
            let start = guide - (end ? grid.nearest(to: duration) : 0)
            guard start >= 0 else { return }
            let difference = abs(start - position)
            guard difference <= distance, closest == nil || difference < distance,
                  firstFree(start) == start else { return }
            closest = TimelinePlacement(position: start, guide: guide)
            distance = difference
        }

        consider(snapping.playhead)
        consider(snapping.playhead, end: true)
        for track in tracks {
            for clip in track.placements where !ignored.contains(clip.id) {
                consider(clip.position)
                consider(clip.end, end: true)
            }
        }
        // Give deliberate clip and playhead alignment precedence over nearby ruler ticks.
        if closest == nil && snapping.rulerStep > 0 {
            let step = snapping.rulerStep
            consider((position + step / 2) / step * step)
            consider((position + duration + step / 2) / step * step, end: true)
        }
        return closest ?? TimelinePlacement(position: firstFree(frame), guide: nil)
    }

    package func primaryGap(at time: Int64) -> Range<Int64>? {
        let main = tracks[primaryIndex]
        let right = main.placements(intersecting: time...time).endIndex
        guard right < main.placements.count else { return nil }
        let start = right == 0 ? 0 : frameGrid.atOrAfter(main.placements[right - 1].end)
        let end = main.placements[right].position
        guard start <= time, time < end, end - start >= frameGrid.frameTicks else { return nil }
        return start..<end
    }

    /// Close the selected gap by one shared frame-aligned shift, keeping earlier clips in place.
    @discardableResult
    package mutating func closePrimaryGap(_ gap: Range<Int64>, linked: Bool) -> Int64 {
        guard primaryGap(at: gap.lowerBound) == gap else { return 0 }
        guard let removed = closeGaps([gap], linked: linked).first else { return 0 }
        return removed.upperBound - removed.lowerBound
    }

    /// Returned intervals use the timeline coordinates from before compaction.
    package mutating func closePrimaryGaps(linked: Bool) -> [Range<Int64>] {
        let grid = frameGrid
        var previousEnd: Int64 = 0
        var gaps: [Range<Int64>] = []
        for clip in tracks[primaryIndex].placements {
            let start = grid.atOrAfter(previousEnd)
            if clip.position - start >= grid.frameTicks { gaps.append(start..<clip.position) }
            previousEnd = clip.end
        }
        return closeGaps(gaps, linked: linked)
    }

    private mutating func closeGaps(_ gaps: [Range<Int64>], linked: Bool) -> [Range<Int64>] {
        guard !gaps.isEmpty else { return [] }
        let grid = frameGrid
        let main = primaryIndex
        let lanes = linked ? allTracks : [tracks[main]]
        var cursors = Array(repeating: GapLaneCursor(), count: lanes.count)
        var removed: [Range<Int64>] = []
        var shift: Int64 = 0
        for gap in gaps {
            var space = gap.upperBound - gap.lowerBound
            for lane in lanes.indices {
                let available = cursors[lane].freeSpace(in: lanes[lane], before: gap.upperBound, shiftedBy: shift)
                space = min(space, available)
            }
            let distance = grid.atOrBefore(space)
            if distance > 0 {
                removed.append((gap.upperBound - distance)..<gap.upperBound)
                shift += distance
            }
        }
        guard !removed.isEmpty else { return [] }
        for lane in tracks.indices where linked || lane == main { tracks[lane].closeGaps(removed) }
        if linked {
            for lane in audioTracks.indices { audioTracks[lane].closeGaps(removed) }
        }
        return removed
    }

    public mutating func remove(_ id: UUID) {
        remove([id])
    }

    /// Delete exactly this lane. Linked clips on other lanes retain their original timing.
    @discardableResult
    package mutating func removeTrack(_ id: UUID) -> Bool {
        let removed: TimelineTrack
        if let index = audioTracks.firstIndex(where: { $0.id == id }) {
            removed = audioTracks.remove(at: index)
        } else if let index = tracks.firstIndex(where: { $0.id == id }) {
            removed = tracks[index]
            if removed.isPrimary {
                // Prefer the next video lane below, then the closest one above.
                let next = tracks.indices.dropFirst(index + 1).first { tracks[$0].kind == .video }
                    ?? tracks.indices.prefix(index).last { tracks[$0].kind == .video }
                if let next {
                    tracks[next].isPrimary = true
                    tracks.remove(at: index)
                } else {
                    guard !removed.placements.isEmpty else { return false }
                    tracks[index].placements.removeAll()
                }
            } else {
                tracks.remove(at: index)
            }
            let primaryID = tracks[primaryIndex].id
            for lane in audioTracks.indices where id != primaryID && audioTracks[lane].sourceVideoTrackID == id {
                audioTracks[lane].sourceVideoTrackID = primaryID
            }
        } else {
            return false
        }
        discardUnusedClipMedia(Set(removed.placements.map(\.clip.mediaID)))
        if duration == 0 { canvas = nil }
        return true
    }

    @discardableResult
    public mutating func remove(_ ids: Set<UUID>, rippleSingleTrack: Bool = true) -> Bool {
        guard !ids.isEmpty else { return false }
        let rippleGrid = rippleSingleTrack && tracks.count == 1 && audioTracks.isEmpty ? frameGrid : nil
        var removedSources: Set<UUID> = []
        for index in tracks.indices {
            removedSources.formUnion(tracks[index].removeClips(ids, rippleGrid: rippleGrid))
        }
        for index in audioTracks.indices {
            removedSources.formUnion(audioTracks[index].removeClips(ids))
        }
        guard !removedSources.isEmpty else { return false }
        discardUnusedClipMedia(removedSources)
        clearEmptyTracks()
        if duration == 0 { canvas = nil }
        return true
    }

    private mutating func discardUnusedClipMedia(_ removedSources: Set<UUID>) {
        let unused = removedSources.subtracting(placements.lazy.map(\.clip.mediaID))
        media.removeAll { ($0.kind == .text || $0.aiSegmentNumber != nil) && unused.contains($0.id) }
    }

    package var hasEmptyAuxiliaryTracks: Bool {
        tracks.contains { !$0.isPrimary && $0.placements.isEmpty } || audioTracks.contains { $0.placements.isEmpty }
    }

    /// Run after all placements have reached their destinations. The main video lane is the drop target
    /// for an empty project and keeps its identity when its contents move to an overlay.
    @discardableResult
    package mutating func clearEmptyTracks() -> Bool {
        guard hasEmptyAuxiliaryTracks else { return false }
        let removed = Self.pruneEmptyTracks(visual: &tracks, audio: &audioTracks)
        if var session = speechCut, case .timeline(let original) = session.source {
            // An empty lane has no speech. Keep saved whole-timeline recognition resumable on reopen.
            var visual = original.tracks, audio = original.audioTracks
            if !Self.pruneEmptyTracks(visual: &visual, audio: &audio).isEmpty {
                session.source = .timeline(.init(tracks: visual, audioTracks: audio, media: original.media))
            }
            session.appliedTrackIDs?.removeAll { removed.contains($0) }
            speechCut = session
        }
        return true
    }

    private static func pruneEmptyTracks(visual: inout [TimelineTrack], audio: inout [TimelineTrack]) -> Set<UUID> {
        let removedVisual = Set(visual.lazy.filter { !$0.isPrimary && $0.placements.isEmpty }.map(\.id))
        let removedAudio = Set(audio.lazy.filter { $0.placements.isEmpty }.map(\.id))
        if !removedVisual.isEmpty {
            visual.removeAll { removedVisual.contains($0.id) }
            if let primary = visual.first(where: \.isPrimary)?.id {
                for index in audio.indices where audio[index].sourceVideoTrackID.map(removedVisual.contains) == true {
                    audio[index].sourceVideoTrackID = primary
                }
            }
        }
        if !removedAudio.isEmpty { audio.removeAll { removedAudio.contains($0.id) } }
        return removedVisual.union(removedAudio)
    }

    private mutating func editTrack<T>(containing id: UUID, _ edit: (inout TimelineTrack, Int) -> T?) -> T? {
        for (index, track) in tracks.enumerated() {
            if let clip = track.placements.firstIndex(where: { $0.id == id }) { return edit(&tracks[index], clip) }
        }
        for (index, track) in audioTracks.enumerated() {
            if let clip = track.placements.firstIndex(where: { $0.id == id }) { return edit(&audioTracks[index], clip) }
        }
        return nil
    }
}

private func destinationIndex(_ destination: TimelineDrop.Destination, kind: TimelineTrack.Kind, in tracks: [TimelineTrack]) -> Int? {
    switch destination {
    case .track(let id): return tracks.firstIndex { $0.id == id && $0.kind == kind }
    case .newTrack(let before):
        guard let before else { return tracks.endIndex }
        return tracks.firstIndex { $0.id == before }
    }
}

private func separatingTextTracks(_ tracks: [TimelineTrack], media: [Media]) -> [TimelineTrack] {
    let titles = Set(media.lazy.filter { $0.kind == .text }.map(\.id))
    return tracks.flatMap { track -> [TimelineTrack] in
        guard !track.isAudio, !track.placements.isEmpty else { return [track] }
        let text = track.placements.filter { titles.contains($0.clip.mediaID) }
        var remaining = track
        remaining.isTextTrack = nil
        guard !text.isEmpty else { return [remaining] }
        if !track.isPrimary && text.count == track.placements.count {
            remaining.isTextTrack = true
            return [remaining]
        }
        remaining.placements.removeAll { titles.contains($0.clip.mediaID) }
        return [TimelineTrack(isText: true, placements: text), remaining]
    }
}

private func insertMovedClip(_ clip: PlacedClip, at index: Int, destination: TimelineDrop.Destination,
                             in tracks: inout [TimelineTrack], audioSource: UUID? = nil, isText: Bool = false) {
    switch destination {
    case .track: insertPlacement(clip, into: &tracks[index])
    case .newTrack: tracks.insert(TimelineTrack(sourceVideoTrackID: audioSource, isText: isText, placements: [clip]), at: index)
    }
}

extension TimelineBoundaryEdit {
    /// A stationary source strip. The view reveals just the interval between the pointer and the original cut.
    package func previewSource(for placement: PlacedClip, edge: TimelineClipEdge, visibleEdge: Int64, media: Media) -> PlacedClip {
        var extended = placement
        let offset = edge == .leading
            ? max(limits.lowerBound, min(0, visibleEdge - placement.position))
            : min(limits.upperBound, max(0, visibleEdge - placement.end))
        extended.apply(offset: offset, to: edge, still: media.kind.isStill)
        return extended
    }
}

private extension PlacedClip {
    func time(of edge: TimelineClipEdge) -> Int64 { edge == .leading ? position : end }

    mutating func apply(offset: Int64, to edge: TimelineClipEdge?, still: Bool) {
        switch edge {
        case .leading:
            if var speed = clip.speed {
                let sourceOffset = min(speed.sourceDuration - 1, clip.timeMap.sourceOffset(at: Double(offset)))
                speed.trim(leading: sourceOffset, duration: speed.sourceDuration - sourceOffset)
                clip.start += sourceOffset
                clip.speed = speed
            } else if !still {
                clip.start += offset
            }
            position += offset
            clip.duration -= offset
            clip.videoAdjustments?.shiftKeys(by: -offset)
            clip.audio?.shift(by: -offset)
            clip.textStyle?.captionTiming?.shiftLocalTimes(by: -offset)
        case .trailing:
            if var speed = clip.speed {
                speed.trim(leading: 0, duration: max(1, clip.timeMap.sourceOffset(at: Double(clip.duration + offset))))
                clip.speed = speed
            }
            let duration = clip.duration + offset
            clip.audio?.resizeTrailing(from: clip.duration, to: duration)
            clip.duration = duration
        case nil:
            position += offset
        }
    }

    mutating func alignPictureKeys(to grid: FrameGrid) {
        let duration = clip.duration
        clip.videoAdjustments?.alignKeys(position: position, duration: duration, grid: grid)
        let start = position
        let first = grid.atOrAfter(start)
        let last = grid.lastFrame(of: start + duration)
        guard first <= last else { return }
        clip.audio?.volume.remapKeys { time in
            guard 0 <= time, time < duration else { return time }
            return min(last, max(first, grid.nearest(to: start + time))) - start
        }
    }
}

/// Earlier clips stay fixed at each cut. Visit each clip once, even when a draft has many gaps.
private struct GapLaneCursor {
    var next = 0
    var previousEnd: Int64 = 0

    mutating func freeSpace(in track: TimelineTrack, before boundary: Int64, shiftedBy shift: Int64) -> Int64 {
        while next < track.placements.count && track.placements[next].position < boundary {
            previousEnd = track.placements[next].end - shift
            next += 1
        }
        guard next < track.placements.count else { return .max }
        return track.placements[next].position - shift - previousEnd
    }
}

private extension TimelineTrack {
    mutating func closeGaps(_ removed: [Range<Int64>]) {
        var next = 0
        var shift: Int64 = 0
        for index in placements.indices {
            while next < removed.count && removed[next].upperBound <= placements[index].position {
                shift += removed[next].upperBound - removed[next].lowerBound
                next += 1
            }
            if shift > 0 { placements[index].position -= shift }
        }
    }

    mutating func removeClips(_ ids: Set<UUID>, rippleGrid: FrameGrid? = nil) -> Set<UUID> {
        var removedSources: Set<UUID> = []
        var removedLength: Int64 = 0
        var remaining: [PlacedClip] = []
        for var placement in placements {
            if ids.contains(placement.id) {
                removedSources.insert(placement.clip.mediaID)
                if let rippleGrid { removedLength += rippleGrid.atOrAfter(placement.clip.duration) }
                continue
            }
            if let rippleGrid, removedLength > 0 {
                let shifted = rippleGrid.nearest(to: placement.position - removedLength)
                placement.position = max(shifted, rippleGrid.atOrAfter(remaining.last?.end ?? 0))
                placement.alignPictureKeys(to: rippleGrid)
            }
            remaining.append(placement)
        }
        if !removedSources.isEmpty { placements = remaining }
        return removedSources
    }

    mutating func restoreAudioVideoLinks(_ links: [UUID: UUID]) {
        for index in placements.indices {
            if let link = links[placements[index].id] { placements[index].clip.audioVideoLink = link }
        }
    }

    mutating func apply(offset: Int64, edge: TimelineClipEdge?, to ids: Set<UUID>, stillSources: Set<UUID> = []) {
        for index in placements.indices where ids.contains(placements[index].id) {
            placements[index].apply(offset: offset, to: edge, still: stillSources.contains(placements[index].clip.mediaID))
        }
    }
}

private func insertPlacement(_ placement: PlacedClip, into track: inout TimelineTrack) {
    let index = track.placements.firstIndex { $0.position >= placement.position } ?? track.placements.endIndex
    track.placements.insert(placement, at: index)
}

/// Match source lanes to free lanes in stacking order. Prefer their original tracks,
/// then maximize reuse so a multi-track paste only creates the layers it needs.
private func matchingPasteTracks(_ sources: [TimelineTrack], in tracks: [TimelineTrack]) -> [UUID?] {
    enum Step { case reuse, skipTrack, newTrack }
    var steps = Array(repeating: Array(repeating: Step.newTrack, count: tracks.count), count: sources.count)
    var below = Array(repeating: 0, count: tracks.count + 1)
    for i in sources.indices.reversed() {
        let lane = sources[i]
        var scores = below
        for j in tracks.indices.reversed() {
            let track = tracks[j]
            if scores[j + 1] > below[j] {
                scores[j] = scores[j + 1]
                steps[i][j] = .skipTrack
            }
            guard lane.kind == track.kind else { continue }
            let preferred = lane.id == track.id || (lane.isPrimary && track.isPrimary)
            let score = 1 + (preferred ? sources.count : 0) + below[j + 1]
            guard score >= scores[j], lane.placements.allSatisfy({ copy in
                !track.placements(intersecting: copy.position...copy.end).contains {
                    $0.end > copy.position && $0.position < copy.end
                }
            }) else { continue }
            scores[j] = score
            steps[i][j] = .reuse
        }
        below = scores
    }

    var ids = Array<UUID?>(repeating: nil, count: sources.count)
    var i = 0, j = 0
    while i < sources.count && j < tracks.count {
        switch steps[i][j] {
        case .reuse: ids[i] = tracks[j].id; i += 1; j += 1
        case .skipTrack: j += 1
        case .newTrack: i += 1
        }
    }
    return ids
}

@discardableResult
private func pasteLanes(_ sources: [TimelineTrack], into tracks: inout [TimelineTrack],
                        makeTrack: (TimelineTrack) -> TimelineTrack) -> [UUID: UUID] {
    let matches = matchingPasteTracks(sources, in: tracks)
    var destinations: [UUID: UUID] = [:]
    var lowerBound = 0
    for (i, lane) in sources.enumerated() {
        let index: Int
        if let match = matches[i], let existing = tracks.firstIndex(where: { $0.id == match }) {
            index = existing
        } else {
            // Keep new lanes beside their sources, between any matched layers of the group.
            let next = matches.dropFirst(i + 1).lazy.compactMap { $0 }.first
            let upperBound = tracks.firstIndex { $0.id == next } ?? tracks.endIndex
            let original = tracks.firstIndex { $0.id == lane.id || (lane.isPrimary && $0.isPrimary) }
            index = min(upperBound, max(lowerBound, original ?? (lane.isAudio ? upperBound : lowerBound)))
            tracks.insert(makeTrack(lane), at: index)
        }
        lowerBound = index + 1
        destinations[lane.id] = tracks[index].id
        for clip in lane.placements { insertPlacement(clip, into: &tracks[index]) }
    }
    return destinations
}

private func firstFreePosition(in track: TimelineTrack, startingAt start: Int64, duration: Int64,
                               grid: FrameGrid, ignoring ignored: UUID? = nil) -> Int64 {
    var position = start
    for clip in track.placements where clip.id != ignored {
        if position + duration <= clip.position { break }
        position = max(position, grid.atOrAfter(clip.end))
    }
    return position

}

package struct CompoundSelection {
    fileprivate let contents: TimelineClipboard
    package let source: Draft
    package let start: Int64
    package let ids: Set<UUID>
}

extension Draft {
    /// A single visual layer on its own clock. Embedded compound audio is exported on the audio lanes.
    static func exportLayer(canvas: Canvas, media: Media, clip: Clip, adjustments: VideoAdjustments?) -> Draft {
        var layer = Draft()
        layer.customCanvas = canvas
        layer.media = [media]
        var visual = clip
        visual.embeddedAudio = nil
        visual.videoAdjustments = adjustments
        layer.tracks = [TimelineTrack(isPrimary: true, placements: [PlacedClip(clip: visual, position: 0)])]
        return layer
    }

    package func compoundSelection(_ ids: Set<UUID>) -> CompoundSelection? {
        guard let contents = copyClips(ids),
              contents.tracks.contains(where: { !$0.isAudio }) else { return nil }
        let items = contents.tracks.flatMap(\.placements)
        guard items.count == ids.count, let first = items.map(\.position).min() else { return nil }
        var source = Draft()
        source.customCanvas = renderCanvas
        source.media = contents.media
        let lanes = contents.tracks.map { original in
            var lane = original
            for i in lane.placements.indices { lane.placements[i].position -= first }
            return lane
        }
        source.tracks = lanes.filter { !$0.isAudio }
        if !source.tracks.contains(where: \.isPrimary) { source.tracks.append(TimelineTrack(isPrimary: true)) }
        source.audioTracks = lanes.filter(\.isAudio)
        return CompoundSelection(contents: contents, source: source, start: first, ids: ids)
    }

    package var nextCompoundName: String {
        let names = Set(media.filter(\.isCompound).map(\.name))
        var index = 1
        while names.contains("复合片段 \(index)") { index += 1 }
        return "复合片段 \(index)"
    }

    package mutating func replaceWithCompound(_ selection: CompoundSelection, rendered: Media) -> PlacedClip? {
        guard renderCanvas == selection.source.renderCanvas, copyClips(selection.ids) == selection.contents,
              rendered.kind == .video, rendered.url != nil, rendered.canvas.width == renderCanvas.width,
              rendered.canvas.height == renderCanvas.height, rendered.duration >= selection.source.duration,
              let topID = selection.contents.tracks.first(where: { !$0.isAudio })?.id,
              let top = tracks.firstIndex(where: { $0.id == topID }) else { return nil }
        let duration = selection.source.duration
        var asset = Media(url: rendered.url, start: rendered.start, duration: duration, canvas: renderCanvas,
                          hasAudio: rendered.hasAudio)
        asset.compoundContents = selection.contents
        var clip = Clip(mediaID: asset.id, start: asset.start, duration: duration)
        if asset.hasAudio { clip.embeddedAudio = true }
        let result = PlacedClip(clip: clip, position: selection.start)
        // Delete in place. Ripple deletion would move unrelated clips into the selected span.
        for i in tracks.indices { tracks[i].placements.removeAll { selection.ids.contains($0.id) } }
        for i in audioTracks.indices { audioTracks[i].placements.removeAll { selection.ids.contains($0.id) } }
        // Keep the highest selected layer's rank. Reuse a video lane if everything between
        // that rank and the lane is clear throughout the result's span.
        var destination: Int?
        for i in top..<tracks.count {
            if tracks[i].placements.contains(where: { $0.position < result.end && $0.end > result.position }) { break }
            if tracks[i].kind == .video { destination = i; break }
        }
        if let destination {
            insertPlacement(result, into: &tracks[destination])
        } else {
            tracks.insert(TimelineTrack(placements: [result]), at: top)
        }
        media.append(asset)
        clearEmptyTracks()
        return result
    }
}

public struct DraftStore {
    public let url: URL

    public init(url: URL) { self.url = url }

    public func load() throws -> Draft {
        guard FileManager.default.fileExists(atPath: url.path) else { return Draft() }
        return try loadExisting()
    }

    func loadExisting() throws -> Draft {
        let decoder = JSONDecoder()
        decoder.userInfo[.draftProjectDirectory] = projectDirectory
        decoder.userInfo[.aiWorkspaceDirectory] = aiWorkspaceDirectory
        decoder.userInfo[.generatedMediaDirectory] = generatedMediaDirectory
        return try decoder.decode(Draft.self, from: Data(contentsOf: url))
    }

    public func save(_ draft: Draft) throws {
        try write(encoded(draft))
    }

    package func encoded(_ draft: Draft) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.userInfo[.draftProjectDirectory] = projectDirectory
        return try encoder.encode(draft)
    }

    package func write(_ data: Data) throws {
        if projectDirectory == nil {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try data.write(to: url, options: .atomic)
    }

}

extension Draft {
    package mutating func simplifySpeechCaptions() -> Int {
        updateSpeechCaptionPlacements { $0.simplifiedSpeechCaption() }
    }

    private mutating func resizeSpeechCaptions(from old: Canvas, to new: Canvas) {
        let before = TextStyle.speechCaptionPreset(for: old)
        let after = TextStyle.speechCaptionPreset(for: new)
        let widthRatio = Double(new.width) / Double(max(1, old.width))
        let heightRatio = Double(new.height) / Double(max(1, old.height))
        let fontRatio = Double(min(new.width, new.height)) / Double(max(1, min(old.width, old.height)))
        _ = updateSpeechCaptionPlacements { placement in
            guard var style = placement.clip.textStyle, style.isSpeechCaption else { return nil }
            style.fontSize = style.fontSize == before.fontSize ? after.fontSize
                : Int(min(1000, max(6, (Double(style.fontSize) * fontRatio).rounded())))
            let position = style.transform
            style.transform = TextTransform(x: position.x * widthRatio,
                                            y: position.y == before.transform.y ? after.transform.y : position.y * heightRatio,
                                            scale: position.scale)
            var updated = placement
            updated.clip.textStyle = style
            return updated
        }
    }

    private mutating func updateSpeechCaptionPlacements(_ edit: (PlacedClip) -> PlacedClip?) -> Int {
        var count = 0
        for lane in tracks.indices where tracks[lane].kind == .text {
            for index in tracks[lane].placements.indices {
                guard let clip = edit(tracks[lane].placements[index]) else { continue }
                tracks[lane].placements[index] = clip
                count += 1
            }
        }
        guard var session = speechCut else { return count }
        // The original mix and applied placements must still match when the user reopens the cut.
        session.applied = session.applied?.map { item in
            SpeechCutItem(trackID: item.trackID, placement: edit(item.placement) ?? item.placement)
        }
        if case .timeline(var original) = session.source {
            original.tracks = original.tracks.map { track in
                guard track.kind == .text else { return track }
                var updated = track
                updated.placements = track.placements.map { edit($0) ?? $0 }
                return updated
            }
            session.source = .timeline(original)
        }
        speechCut = session
        return count
    }

    package func speechCutSource(for clipID: UUID) -> SpeechCutSource? {
        let partners = alignedCounterparts(for: [clipID])
        let audioIDs = partners.union([clipID])
        for track in audioTracks {
            guard let audio = track.placements.first(where: { audioIDs.contains($0.id) }) else { continue }
            let videoIDs = alignedCounterparts(for: [audio.id])
            let videos = tracks.flatMap { lane in
                lane.placements.filter { videoIDs.contains($0.id) }.map { SpeechCutItem(trackID: lane.id, placement: $0) }
            }
            return SpeechCutSource(audio: .init(trackID: track.id, placement: audio), videos: videos)
        }
        return nil
    }

    package var speechCutTimeline: SpeechCutTimeline {
        let ids = Set(placements.map(\.clip.mediaID))
        return SpeechCutTimeline(tracks: tracks, audioTracks: audioTracks, media: media.filter { ids.contains($0.id) })
    }

    package func canResumeSpeechCut(_ session: SpeechCutSession) -> Bool {
        if let pieces = session.applied {
            if case .timeline = session.source,
               session.appliedTrackIDs != allTracks.map(\.id) || pieces.count != clipCount { return false }
            let index = Dictionary(grouping: pieces, by: \.trackID)
            let matched = allTracks.reduce(0) { count, track in
                guard let items = index[track.id] else { return count }
                let current = Dictionary(uniqueKeysWithValues: track.placements.map { ($0.id, $0) })
                return count + items.filter { current[$0.placement.id] == $0.placement }.count
            }
            return matched == pieces.count
        }
        switch session.source {
        case .clip(let source): return speechCutSource(for: source.audio.placement.id) == source
        case .timeline(let timeline): return timeline == speechCutTimeline
        }
    }

    /// Reuse the timeline positions of the existing media. The selected words can change
    /// subtitle content, but cannot move a cut or close a gap on any media track.
    package mutating func updateSpeechCutCaptions(_ session: SpeechCutSession) throws -> PlacedClip {
        guard canResumeSpeechCut(session), session.currentRecognition else { throw SpeechCutError.obsolete }
        let spans = session.spans(grid: frameGrid, trimPauses: false)
        guard !spans.isEmpty else { throw SpeechCutError.emptySelection }
        var saved = session
        typealias Window = (range: Range<Int64>, position: Int64, audio: PlacedClip?)
        var windows: [Window] = []
        var oldTitles = session.generatedCaptionIDs ?? []
        var originalAudio: PlacedClip?
        switch session.source {
        case .clip(let source):
            let original = source.audio.placement
            originalAudio = original
            let pieces = session.applied ?? [source.audio] + source.videos
            let audio = pieces.filter { $0.trackID == source.audio.trackID }.map(\.placement).sorted { $0.position < $1.position }
            let audioIDs = Set(audio.map(\.id))
            for title in tracks.filter({ $0.kind == .text }).flatMap(\.placements) {
                guard let style = title.clip.textStyle, let timing = style.captionTiming, timing.text == style.content,
                      let id = timing.audioClipID, audioIDs.contains(id) else { continue }
                oldTitles.insert(title.id)
            }
            for (index, piece) in audio.enumerated() {
                let lo = original.clip.timeMap.timelineOffset(at: piece.clip.start - original.clip.start)
                let range = session.appliedRanges.flatMap { $0.count == audio.count ? $0[index] : nil }
                    ?? (lo..<(lo + piece.clip.duration))
                windows.append((range, piece.position, piece))
            }
            saved.applied = pieces.filter { !oldTitles.contains($0.placement.id) }
        case .timeline(let snapshot):
            let ranges: [Range<Int64>]
            if let stored = session.appliedRanges { ranges = stored }
            else if let applied = session.applied {
                // Old mixes saved the original clock in each generated caption. Recover the
                // actual cuts from those clocks even if the user has since changed checkmarks.
                let originalTracks = Set((snapshot.tracks + snapshot.audioTracks).map(\.id))
                let generated = applied.filter { !originalTracks.contains($0.trackID) && $0.placement.clip.textStyle?.captionTiming != nil }
                oldTitles.formUnion(generated.map(\.placement.id))
                let offsets = generated.compactMap { item -> (position: Int64, offset: Int64)? in
                    let title = item.placement
                    guard let first = title.clip.textStyle?.captionTiming?.units.first else { return nil }
                    let position = title.position + first.start
                    return (position, first.sourceStart - position)
                }.sorted { $0.position < $1.position }
                // Every old kept run that generated a caption starts on the frame at or before
                // its first word. Adjacent cues with the same displacement share a media window.
                var starts: [(dest: Int64, offset: Int64)] = []
                for cue in offsets where starts.last?.offset != cue.offset {
                    starts.append((frameGrid.atOrBefore(cue.position), cue.offset))
                }
                if starts.isEmpty {
                    var legacy = session
                    legacy.selected = session.selectedOriginalIDs
                    legacy.phrases = session.originalPhrases
                    let candidate = legacy.spans(grid: frameGrid, withUnits: false, joinPhrases: false).map(\.range)
                    // With no saved subtitle clocks, validate against the actual media slices.
                    guard legacyMixMatches(candidate, snapshot: snapshot, applied: applied) else {
                        throw SpeechCutError.changedResult
                    }
                    ranges = candidate
                } else {
                    starts[0].dest = 0
                    ranges = starts.enumerated().map { i, item in
                        let end = i + 1 < starts.count ? starts[i + 1].dest : duration
                        return (item.dest + item.offset)..<(end + item.offset)
                    }
                }
            } else { ranges = [0..<snapshot.duration] }
            var destination: Int64 = 0
            for range in ranges {
                windows.append((range, destination, nil))
                destination += range.upperBound - range.lowerBound
            }
        }
        let originalMap = originalAudio?.clip.timeMap
        var titles: [PlacedClip] = []
        for window in windows {
            for span in spans where window.range.overlaps(span.range) {
                let lo = max(window.range.lowerBound, span.range.lowerBound)
                let hi = min(window.range.upperBound, span.range.upperBound)
                let local = (lo - span.range.lowerBound)..<(hi - span.range.lowerBound)
                let units = span.units.compactMap { unit -> SpeechAlignment.Unit? in
                    guard let t = unit.time else { return unit }
                    guard t.lowerBound < local.upperBound, t.upperBound > local.lowerBound else { return nil }
                    let time = (max(t.lowerBound, local.lowerBound) - local.lowerBound)..<(min(t.upperBound, local.upperBound) - local.lowerBound)
                    return .init(character: unit.character, time: time, manuscript: unit.manuscript, display: unit.display, spoken: unit.spoken)
                }
                let position = window.position + lo - window.range.lowerBound
                let captions = makeSpeechCaptions(.init(units: units), covering: position..<(position + hi - lo), source: window.audio) { tick in
                    guard let originalAudio, let originalMap else { return lo + tick }
                    return originalAudio.clip.start + originalMap.sourceOffset(at: Double(lo + tick))
                }
                titles += captions
            }
        }
        let (track, sources) = speechCaptionTrack(titles, over: tracks)
        guard let first = track.placements.first else { throw SpeechCutError.emptySelection }
        _ = remove(oldTitles)
        media += sources
        tracks.insert(track, at: 0)
        saved.appliedRanges = windows.map(\.range)
        saved.generatedCaptionIDs = Set(titles.map(\.id))
        if case .timeline = session.source {
            saved.applied = allTracks.flatMap { track in track.placements.map { .init(trackID: track.id, placement: $0) } }
            saved.appliedTrackIDs = allTracks.map(\.id)
        } else {
            saved.applied?.append(contentsOf: track.placements.map { SpeechCutItem(trackID: track.id, placement: $0) })
        }
        speechCut = saved
        return first
    }

    private func legacyMixMatches(_ ranges: [Range<Int64>], snapshot: SpeechCutTimeline, applied: [SpeechCutItem]) -> Bool {
        for track in snapshot.audioTracks {
            let actual = applied.filter { $0.trackID == track.id }.map(\.placement).sorted { $0.position < $1.position }
            var expected: [ClipAlignment] = []
            var position: Int64 = 0
            for range in ranges {
                for item in track.placements {
                    let lo = max(item.position, range.lowerBound), hi = min(item.end, range.upperBound)
                    if lo < hi {
                        let slice = item.speechSlice((lo - item.position)..<(hi - item.position), at: position + lo - range.lowerBound)
                        expected.append(ClipAlignment(slice))
                    }
                }
                position += range.upperBound - range.lowerBound
            }
            if actual.map(ClipAlignment.init) != expected { return false }
        }
        return !ranges.isEmpty
    }

    /// All validation and construction finish before the timeline changes.
    package mutating func applySpeechCut(_ session: SpeechCutSession) throws -> PlacedClip {
        guard canResumeSpeechCut(session) else {
            throw session.applied == nil ? SpeechCutError.obsolete : SpeechCutError.changedResult
        }
        let spans = session.spans(grid: frameGrid)
        guard session.currentRecognition, !session.selected.isEmpty else { throw SpeechCutError.emptySelection }
        guard !spans.isEmpty else { throw SpeechCutError.silentSelection }
        let source: SpeechCutSource
        switch session.source {
        case .clip(let target): source = target
        case .timeline(let original): return try applyTimelineSpeechCut(session, original: original, spans: spans)
        }
        let original = source.audio.placement
        let inputs = [source.audio] + source.videos
        let replaced = Set((session.applied ?? inputs).map(\.placement.id))
        var pieces: [UUID: [PlacedClip]] = [:]
        var titles: [PlacedClip] = []
        var position = original.position
        let map = original.clip.timeMap
        for span in spans {
            let audio = original.speechSlice(span.range, at: position)
            pieces[source.audio.trackID, default: []].append(audio)
            for video in source.videos {
                pieces[video.trackID, default: []].append(video.placement.speechSlice(span.range, at: position))
            }
            if session.includeCaptions {
                let captions = makeSpeechCaptions(.init(units: span.units), covering: position..<audio.end, source: audio, holdTail: true) { tick in
                    original.clip.start + map.sourceOffset(at: Double(span.range.lowerBound + tick))
                }
                titles += captions
            }
            position = audio.end
        }
        let output = original.position..<position
        for track in allTracks where pieces[track.id] != nil {
            guard !track.placements.contains(where: { !replaced.contains($0.id) && ($0.position..<$0.end).overlaps(output) })
            else { throw SpeechCutError.occupied }
        }

        // Supersede earlier automatic captions for this take. Free-standing titles, altered wording
        // and captions from other takes keep their own timeline positions.
        let previousTitles = tracks.filter { $0.kind == .text }.flatMap(\.placements).filter { placement in
            if replaced.contains(placement.id) { return true }
            guard session.applied == nil, let style = placement.clip.textStyle, let timing = style.captionTiming else { return false }
            return timing.audioClipID == original.id && timing.text == style.content
        }
        _ = remove(Set(previousTitles.map(\.id)))

        func replace(in track: inout TimelineTrack) {
            guard let new = pieces[track.id] else { return }
            track.placements.removeAll { replaced.contains($0.id) }
            track.placements.append(contentsOf: new)
            track.placements.sort { $0.position < $1.position }
        }
        for index in tracks.indices { replace(in: &tracks[index]) }
        for index in audioTracks.indices { replace(in: &audioTracks[index]) }
        if !titles.isEmpty {
            let (lane, textMedia) = speechCaptionTrack(titles, over: tracks)
            tracks.insert(lane, at: 0)
            media += textMedia
            pieces[lane.id] = lane.placements
        }
        var saved = session
        saved.appliedRanges = spans.map(\.range)
        saved.generatedCaptionIDs = Set(titles.map(\.id))
        saved.applied = pieces.flatMap { lane, clips in clips.map { SpeechCutItem(trackID: lane, placement: $0) } }
        speechCut = saved
        return pieces[source.audio.trackID]![0]
    }

    private mutating func applyTimelineSpeechCut(_ session: SpeechCutSession, original: SpeechCutTimeline,
                                                 spans: [SpeechCutSession.Span]) throws -> PlacedClip {
        let stills = Set(original.media.filter { $0.kind.isStill }.map(\.id))
        var cursor: Int64 = 0
        let edits = spans.map { span in
            defer { cursor += span.range.upperBound - span.range.lowerBound }
            return (source: span.range, destination: cursor)
        }
        var audioSlices = Array(repeating: [UUID: UUID](), count: edits.count)
        func cutLane(_ original: TimelineTrack) -> TimelineTrack {
            var track = original
            track.placements = []
            for (index, edit) in edits.enumerated() {
                for item in original.placements(intersecting: edit.source.lowerBound...edit.source.upperBound) {
                    let lo = max(item.position, edit.source.lowerBound)
                    let hi = min(item.end, edit.source.upperBound)
                    guard lo < hi else { continue }
                    if session.includeCaptions, let style = item.clip.textStyle, style.captionTiming?.text == style.content { continue }
                    let local = (lo - item.position)..<(hi - item.position)
                    var part = item.speechSlice(local, at: edit.destination + lo - edit.source.lowerBound,
                                                still: stills.contains(item.clip.mediaID))
                    if original.isAudio { audioSlices[index][item.id] = part.id }
                    if let timing = part.clip.textStyle?.captionTiming {
                        part.clip.textStyle?.captionTiming = timing.sliced(to: local, audioClips: audioSlices[index])
                    }
                    track.placements.append(part)
                }
            }
            return track
        }
        let audio = original.audioTracks.map(cutLane).filter { !$0.placements.isEmpty }
        var visual = original.tracks.map(cutLane).filter { $0.isPrimary || !$0.placements.isEmpty }
        var newMedia: [Media] = []
        var generatedTitles = Set<UUID>()
        if session.includeCaptions {
            var titles: [PlacedClip] = []
            for (span, edit) in zip(spans, edits) {
                let end = edit.destination + (edit.source.upperBound - edit.source.lowerBound)
                let captions = makeSpeechCaptions(.init(units: span.units), covering: edit.destination..<end, source: nil, holdTail: true) {
                    edit.source.lowerBound + $0
                }
                titles += captions
            }
            generatedTitles = Set(titles.map(\.id))
            if !titles.isEmpty {
                let result = speechCaptionTrack(titles, over: visual)
                visual.insert(result.track, at: 0)
                newMedia = result.media
            }
        }
        guard let first = audio.flatMap(\.placements).min(by: { $0.position < $1.position })
                ?? visual.flatMap(\.placements).min(by: { $0.position < $1.position }) else {
            throw SpeechCutError.emptySelection
        }
        tracks = visual
        audioTracks = audio
        let used = Set(placements.map(\.clip.mediaID))
        media.removeAll { $0.kind == .text && !used.contains($0.id) }
        let existing = Set(media.map(\.id))
        media += original.media.filter { used.contains($0.id) && !existing.contains($0.id) }
        media += newMedia
        var saved = session
        saved.appliedRanges = spans.map(\.range)
        saved.generatedCaptionIDs = generatedTitles
        saved.applied = allTracks.flatMap { lane in lane.placements.map { SpeechCutItem(trackID: lane.id, placement: $0) } }
        saved.appliedTrackIDs = allTracks.map(\.id)
        speechCut = saved
        return first
    }

}

private extension PlacedClip {
    func simplifiedSpeechCaption() -> Self? {
        guard var style = clip.textStyle, let timing = style.captionTiming else { return nil }
        let content = SpeechAlignment.simplifiedChinese(style.content)
        let convertedTiming = timing.simplifiedChinese()
        guard content != style.content || convertedTiming != timing else { return nil }
        style.content = content
        style.captionTiming = convertedTiming
        var updated = self
        updated.clip.textStyle = style
        return updated
    }

    func speechSlice(_ range: Range<Int64>, at position: Int64, still: Bool = false) -> PlacedClip {
        let map = clip.timeMap
        let lower = min(clip.sourceDuration - 1, map.sourceOffset(at: Double(range.lowerBound)))
        let upper = min(clip.sourceDuration, max(lower + 1, map.sourceOffset(at: Double(range.upperBound))))
        var part = clip
        part.id = UUID()
        if !still { part.start += lower }
        part.duration = range.upperBound - range.lowerBound
        if let speed = part.speed {
            let head = upper < speed.sourceDuration ? speed.split(at: upper).0 : speed
            part.speed = lower > 0 ? head.split(at: lower).1 : head
        }
        if let settings = part.videoAdjustments {
            let head = range.upperBound < clip.duration ? settings.split(at: range.upperBound).0 : settings
            part.videoAdjustments = range.lowerBound > 0 ? head.split(at: range.lowerBound).1 : head
        }
        if let envelope = part.audio {
            let head = range.upperBound < clip.duration ? envelope.split(at: range.upperBound).0 : envelope
            part.audio = range.lowerBound > 0 ? head.split(at: range.lowerBound).1 : head
        }
        return PlacedClip(clip: part, position: position)
    }
}

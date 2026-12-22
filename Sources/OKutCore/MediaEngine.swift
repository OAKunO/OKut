import AVFoundation
import AudioToolbox
import CoreGraphics
import CoreImage

public enum MediaError: LocalizedError {
    case invalidVideo(String)
    case invalidMedia(String)
    case missingSource(String)
    case emptyTimeline
    case exportUnavailable
    case codecUnavailable(VideoExportCodec)
    case sourceDestination

    public var errorDescription: String? {
        switch self {
        case .invalidVideo(let name): return "无法读取「\(name)」的视频轨道，或素材已发生变化。"
        case .invalidMedia(let name): return "无法读取「\(name)」，或素材格式不受支持。"
        case .missingSource(let name): return "找不到「\(name)」。请将素材放回原位置后重试。"
        case .emptyTimeline: return "时间线上需要至少一个片段。"
        case .exportUnavailable: return "当前草稿无法导出为 MP4。"
        case .codecUnavailable(let codec): return "当前草稿无法使用 \(codec.rawValue) 导出。请在导出窗口选择其他视频编码。"
        case .sourceDestination: return "请选择其他文件名，避免覆盖素材原文件。"
        }
    }
}

public enum VideoExportCodec: String, CaseIterable, Sendable {
    case h264 = "H.264 (AVC)"
    case hevc = "H.265 (HEVC)"

    public static func preferred(forFrameDuration duration: CMTime) -> Self {
        duration < CMTime(value: 1, timescale: 30) ? .hevc : .h264
    }

    fileprivate var preset: String {
        switch self {
        case .h264: return AVAssetExportPresetHighestQuality
        case .hevc: return AVAssetExportPresetHEVCHighestQuality
        }
    }
}

public struct RenderedVideo {
    public let asset: AVComposition
    fileprivate let duration: CMTime
    public let videoComposition: AVVideoComposition
    public let audioMix: AVAudioMix?
}

// A processing tap has one stream format per composition track. Keeping incompatible
// source formats apart lets AVPlayer cross camera/microphone cuts with gain enabled.
private enum AudioSourceFormat: Hashable {
    case described([CMFormatDescription])
    case source(UUID)

    func hash(into hasher: inout Hasher) {
        switch self {
        case .described(let descriptions):
            // Equal Core Media descriptions from different files can report different CF hashes.
            // Hash stable format fields and let full description equality distinguish the lanes.
            hasher.combine(0)
            hasher.combine(descriptions.count)
            for description in descriptions {
                hasher.combine(CMFormatDescriptionGetMediaSubType(description))
            }
        case .source(let id):
            hasher.combine(1)
            hasher.combine(id)
        }
    }
}

private struct AudioMixLane: Hashable {
    let format: AudioSourceFormat
    let changesPitch: Bool
}

@MainActor
public final class TimelinePreview {
    public let item: AVPlayerItem
    private let picture: VideoPicture
    private let audioTracks: [UUID: CMPersistentTrackID]
    private var audioUpdate: Task<Void, Never>?
    private var pendingAudio: Draft?
    private var displayedSettings: VideoPicture.Settings?

    fileprivate init(item: AVPlayerItem, picture: VideoPicture, audioTracks: [UUID: CMPersistentTrackID]) {
        self.item = item
        self.picture = picture
        self.audioTracks = audioTracks
    }

    /// Installing new instructions on an item already attached to a player can block the UI.
    /// Stage them on a fresh item backed by the exact same media composition.
    package func retimingTitles(from draft: Draft) async throws -> TimelinePreview {
        var updated = picture
        updated.updateTiming(from: draft)
        let preview = TimelinePreview(item: AVPlayerItem(asset: item.asset), picture: updated, audioTracks: audioTracks)
        try await preview.prepare(from: draft)
        return preview
    }

    fileprivate func prepare(from draft: Draft) async throws {
        _ = await refreshPicture(from: draft)
        try Task.checkCancellation()
        updateAudio(from: draft)
    }

    @discardableResult
    public func updatePicture(from draft: Draft) -> Bool {
        let settings = VideoPicture.settings(in: draft)
        guard displayedSettings != settings else { return false }
        displayedSettings = settings
        item.videoComposition = picture.composition(settings: settings, preview: true)
        return true
    }

    // AVFoundation gained its Sendable annotations in macOS 26. This composition is
    // fully built on one worker and only installed on the main actor after handoff.
    private struct PreparedPicture: @unchecked Sendable {
        let settings: VideoPicture.Settings
        let composition: AVVideoComposition?
    }

    package func refreshPicture(from draft: Draft) async -> Bool {
        let picture = picture, previous = displayedSettings
        let result = await Task.detached(priority: .userInitiated) { () -> PreparedPicture? in
            let settings = VideoPicture.settings(in: draft)
            guard previous != settings else { return nil }
            return PreparedPicture(settings: settings, composition: picture.composition(settings: settings, preview: true))
        }.value
        guard !Task.isCancelled, let result else { return false }
        displayedSettings = result.settings
        item.videoComposition = result.composition
        return true
    }

    public func updateAudio(from draft: Draft) {
        pendingAudio = nil
        audioUpdate?.cancel()
        audioUpdate = nil
        item.audioMix = MediaEngine.audioMix(for: draft.playbackAudioTracks, tracks: audioTracks)
    }
    package func scheduleAudioUpdate(from draft: Draft) {
        pendingAudio = draft
        guard audioUpdate == nil else { return }
        audioUpdate = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(16))
                guard !Task.isCancelled, let self, let snapshot = pendingAudio else { return }
                pendingAudio = nil
                let tracks = audioTracks
                let mix = await Task.detached(priority: .userInitiated) {
                    MediaEngine.audioMix(for: snapshot.playbackAudioTracks, tracks: tracks)
                }.value
                guard !Task.isCancelled else { return }
                item.audioMix = mix
                if pendingAudio == nil { audioUpdate = nil; return }
            }
        }
    }
}

public struct AudioWaveform {
    fileprivate static let empty = AudioWaveform(peaks: [])

    private static let blockSize = 16
    private let levels: [[Float]]
    private let displayScale: Float
    private let accumulatedPower: [Double]

    package init(peaks: [Float], meanSquares: [Double] = []) {
        var integral = [0.0]
        integral.reserveCapacity(meanSquares.count + 1)
        for power in meanSquares { integral.append(integral.last! + power) }
        accumulatedPower = integral
        var levels = [peaks]
        var level = peaks
        while level.count > Self.blockSize {
            var maxima: [Float] = []
            maxima.reserveCapacity((level.count + Self.blockSize - 1) / Self.blockSize)
            for i in stride(from: 0, to: level.count, by: Self.blockSize) {
                maxima.append(level[i..<min(i + Self.blockSize, level.count)].max() ?? 0)
            }
            levels.append(maxima)
            level = maxima
        }
        self.levels = levels
        displayScale = max(0.14, (level.max() ?? 0) * 1.16)
    }

    var hasMeasuredPower: Bool { accumulatedPower.count > 1 }

    /// Integrate mean square pressure across the requested source interval.
    /// Fractional bins keep this usable on trimmed and variably retimed clips.
    func rms(from start: Double, to end: Double) -> Double {
        let count = accumulatedPower.count - 1
        let a = max(0, min(1, start)) * Double(count)
        let b = max(0, min(1, end)) * Double(count)
        guard b > a else { return 0 }
        func integral(at point: Double) -> Double {
            let index = Int(point)
            guard index < count else { return accumulatedPower[count] }
            let bin = accumulatedPower[index + 1] - accumulatedPower[index]
            return accumulatedPower[index] + (point - Double(index)) * bin
        }
        return sqrt(max(0, (integral(at: b) - integral(at: a)) / (b - a)))
    }

    public func amplitude(from start: Double, to end: Double) -> Double {
        let count = levels[0].count
        guard count > 0 else { return 0 }
        var first = min(count - 1, Int(max(0, min(1, start)) * Double(count)))
        var last = max(first + 1, Int(ceil(max(0, min(1, end)) * Double(count))))
        var peak: Float = 0
        // Consume unaligned edges exactly. Whole blocks reuse peaks computed when loading the audio.
        for level in levels {
            let left = (first + Self.blockSize - 1) / Self.blockSize
            let right = last / Self.blockSize
            if last - first <= Self.blockSize || left >= right {
                peak = max(peak, level[first..<last].max() ?? 0)
                break
            }
            peak = max(peak, level[first..<(left * Self.blockSize)].max() ?? 0,
                       level[(right * Self.blockSize)..<last].max() ?? 0)
            first = left
            last = right
        }
        return Double(peak / displayScale)
    }
}

public enum MediaEngine {
    public static func inspect(_ url: URL, expecting kind: Media.Kind? = nil) async throws -> Media {
        if kind == nil || kind == .image {
            if let size = StillImage.dimensions(url) {
                let canvas = Canvas(width: Int(size.width), height: Int(size.height), frameTicks: Canvas.standard.frameTicks)
                return Media(url: url, start: 0, duration: Int64(EditTime.scale) * 5, canvas: canvas, hasAudio: false, kind: .image)
            }
            if kind == .image { throw MediaError.invalidMedia(url.lastPathComponent) }
        }
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard try await asset.load(.isComposable) else { throw MediaError.invalidMedia(url.lastPathComponent) }
        let audio = try await asset.loadTracks(withMediaType: .audio).first
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            guard let audio, let (start, end) = interval(try await audio.load(.timeRange)) else {
                throw MediaError.invalidMedia(url.lastPathComponent)
            }
            return Media(url: url, start: start, duration: end - start, canvas: .standard, hasAudio: true, kind: .audio)
        }
        let (range, size, transform, rate) = try await track.load(.timeRange, .naturalSize, .preferredTransform, .nominalFrameRate)
        let bounds = CGRect(origin: .zero, size: size).applying(transform).standardized
        guard let (start, end) = interval(range),
              bounds.width.isFinite, bounds.height.isFinite, bounds.width >= 2, bounds.height >= 2 else {
            throw MediaError.invalidVideo(url.lastPathComponent)
        }
        let fps = rate.isFinite && rate >= 1 ? Double(rate) : 30
        let frameTicks = max(1, Int64((Double(EditTime.scale) / fps).rounded()))
        let canvas = Canvas(width: Int(bounds.width.rounded()), height: Int(bounds.height.rounded()), frameTicks: frameTicks)
        return Media(
            url: url, start: start, duration: end - start, canvas: canvas,
            hasAudio: audio != nil
        )
    }

    private static func interval(_ range: CMTimeRange) -> (Int64, Int64)? {
        guard range.start.isNumeric, range.end.isNumeric else { return nil }
        let start = CMTimeConvertScale(range.start, timescale: EditTime.scale, method: .roundTowardPositiveInfinity).value
        let end = CMTimeConvertScale(range.end, timescale: EditTime.scale, method: .roundTowardNegativeInfinity).value
        return end > start ? (start, end) : nil
    }

    public static func thumbnails(for media: Media, count: Int = 8) async -> [CGImage] {
        guard count > 0, let url = media.url else { return [] }
        if media.kind == .image { return StillImage.load(url, limit: 320).map { [$0] } ?? [] }
        guard media.kind == .video else { return [] }
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 320, height: 240)
        let tolerance = EditTime.cm(min(15_000, media.duration / Int64(count * 3)))
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        var images: [CGImage] = []
        for index in 0..<count {
            if Task.isCancelled { break }
            let offset = min(media.duration - 1, media.duration * Int64(2 * index + 1) / Int64(2 * count))
            if let frame = try? await generator.image(at: EditTime.cm(media.start + offset)) {
                images.append(frame.image)
            } else if let previous = images.last {
                images.append(previous)
            }
        }
        return images
    }

    public static func draftCover(_ cover: DraftEntry.Cover) async -> CGImage? {
        guard let url = cover.media.url else { return nil }
        if cover.media.kind == .image { return StillImage.load(url, limit: 640) }
        guard cover.media.kind == .video else { return nil }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 360)
        generator.requestedTimeToleranceBefore = EditTime.cm(4_000)
        generator.requestedTimeToleranceAfter = EditTime.cm(4_000)
        return try? await generator.image(at: EditTime.cm(cover.time)).image
    }

    public static func timelineFrames(for media: Media, at times: [Int64]) -> AsyncStream<(Int64, CGImage)> {
        AsyncStream { continuation in
            let task = Task(priority: .utility) {
                defer { continuation.finish() }
                guard let url = media.url, media.kind == .video else { return }
                let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                defer { generator.cancelAllCGImageGeneration() }
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 192, height: 120)
                generator.requestedTimeToleranceBefore = EditTime.cm(4_000)
                generator.requestedTimeToleranceAfter = EditTime.cm(4_000)
                for await result in generator.images(for: times.map(EditTime.cm)) {
                    if Task.isCancelled { break }
                    if case .success(let requested, let image, _) = result {
                        continuation.yield((EditTime.ticks(requested), image))
                    }
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // AVAssetReader can block in copyNextSampleBuffer. A dense timeline can request
    // dozens of sounds at once; keep those waits off Swift's cooperative thread pool.
    private static let waveformQueue = DispatchQueue(label: "com.oakuno.okut.waveform", qos: .utility)

    public static func waveform(for media: Media) async -> AudioWaveform {
        guard !Task.isCancelled, let url = media.url else { return .empty }
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first else { return .empty }
        // The track is handed off once and used exclusively by the serial reader.
        nonisolated(unsafe) let audioTrack = track
        let cancellation = Progress(totalUnitCount: 1)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waveformQueue.async {
                    let result = readWaveform(for: media, asset: asset, track: audioTrack, cancellation: cancellation)
                    continuation.resume(returning: result)
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    private static func readWaveform(for media: Media, asset: AVAsset, track: AVAssetTrack,
                                     cancellation: Progress) -> AudioWaveform {
        guard !cancellation.isCancelled, let reader = try? AVAssetReader(asset: asset) else { return .empty }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return .empty }
        reader.add(output)
        reader.timeRange = CMTimeRange(start: EditTime.cm(media.start), duration: EditTime.cm(media.duration))
        guard reader.startReading() else { return .empty }

        let duration = EditTime.seconds(media.duration)
        guard duration > 0 else { return .empty }
        // Use time-based bins so details don't disappear on longer recordings.
        let bucketCount = Int(min(524_288, max(2048, ceil(duration * 240))))
        var peaks = [Float](repeating: 0, count: bucketCount)
        var squares = [Double](repeating: 0, count: bucketCount)
        var counts = [Int](repeating: 0, count: bucketCount)
        let sourceStart = EditTime.seconds(media.start)
        let bucketsPerSecond = Double(bucketCount) / duration
        while !cancellation.isCancelled, let sample = output.copyNextSampleBuffer() {
            guard let format = CMSampleBufferGetFormatDescription(sample),
                  let pcm = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                  pcm.mSampleRate > 0, pcm.mChannelsPerFrame > 0,
                  let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            var bytes: UnsafeMutablePointer<Int8>?
            var contiguous = 0
            guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &contiguous,
                                              totalLengthOut: nil, dataPointerOut: &bytes) == kCMBlockBufferNoErr,
                  let bytes else { continue }
            let channels = Int(pcm.mChannelsPerFrame)
            let frames = min(CMSampleBufferGetNumSamples(sample), contiguous / (channels * 2))
            let timestamp = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            guard timestamp.isFinite else { continue }
            let raw = UnsafeRawPointer(bytes)
            for frame in stride(from: 0, to: frames, by: 4) {
                let time = timestamp - sourceStart + Double(frame) / pcm.mSampleRate
                let bucket = Int(time * bucketsPerSecond)
                guard peaks.indices.contains(bucket) else { continue }
                var power = 0.0
                for channel in 0..<channels {
                    let offset = (frame * channels + channel) * 2
                    let value = raw.loadUnaligned(fromByteOffset: offset, as: Int16.self)
                    let amplitude = Double(value) / 32768
                    peaks[bucket] = max(peaks[bucket], Float(abs(amplitude)))
                    power += amplitude * amplitude
                }
                squares[bucket] += power
                counts[bucket] += channels
            }
        }
        if cancellation.isCancelled {
            reader.cancelReading()
            return .empty
        }
        guard reader.status == .completed, counts.contains(where: { $0 > 0 }) else { return .empty }
        for i in squares.indices where counts[i] > 0 { squares[i] /= Double(counts[i]) }
        return AudioWaveform(peaks: peaks, meanSquares: squares)
    }

    @MainActor public static func previewSource(_ media: Media) async throws -> AVPlayerItem {
        var draft = Draft()
        draft.append(media)
        return try await preparePreview(draft).item
    }

    @MainActor public static func preparePreview(_ draft: Draft) async throws -> TimelinePreview {
        try await preparePreview(draft, rasterCache: PreviewRasterCache())
    }

    @MainActor package static func preparePreview(_ draft: Draft, rasterCache: PreviewRasterCache) async throws -> TimelinePreview {
        let composition = try await compose(draft, canvas: draft.renderCanvas, forPreview: true, rasterCache: rasterCache)
        try Task.checkCancellation()
        let item = AVPlayerItem(asset: composition.asset)
        let preview = TimelinePreview(item: item, picture: composition.picture, audioTracks: composition.audioTracks)
        try await preview.prepare(from: draft)
        return preview
    }

    public static func render(_ draft: Draft) async throws -> RenderedVideo {
        let composition = try await compose(draft, canvas: draft.renderCanvas)
        guard let picture = composition.picture.composition(settings: VideoPicture.settings(in: draft), preview: false) else {
            throw MediaError.exportUnavailable
        }
        return RenderedVideo(asset: composition.asset, duration: EditTime.cm(draft.duration), videoComposition: picture,
                             audioMix: audioMix(for: draft.playbackAudioTracks, tracks: composition.audioTracks))
    }

    package static func renderCompound(_ draft: Draft, to url: URL) async throws -> Media {
        let composition = try await compose(draft, canvas: draft.renderCanvas, holdCadence: true)
        guard let picture = composition.picture.composition(settings: VideoPicture.settings(in: draft),
                                                            preview: false, transparent: true),
              let exporter = AVAssetExportSession(asset: composition.asset, presetName: AVAssetExportPresetHEVCHighestQualityWithAlpha),
              exporter.supportedFileTypes.contains(.mov) else { throw MediaError.exportUnavailable }
        exporter.videoComposition = picture
        exporter.audioMix = audioMix(for: draft.playbackAudioTracks, tracks: composition.audioTracks)
        exporter.timeRange = CMTimeRange(start: .zero, duration: EditTime.cm(draft.duration))
        try await exporter.export(to: url, as: .mov)
        try Task.checkCancellation()
        return try await inspect(url, expecting: .video)
    }

    static func renderEditingLayer(_ draft: Draft, at position: Int64, to url: URL) async throws -> Media {
        let canvas = draft.renderCanvas
        let composition = try await compose(draft, canvas: canvas, holdCadence: true)
        guard let picture = composition.picture.composition(settings: VideoPicture.settings(in: draft),
                preview: false, transparent: true, timelineOffset: position),
              let exporter = AVAssetExportSession(asset: composition.asset, presetName: AVAssetExportPresetAppleProRes4444LPCM)
        else { throw MediaError.exportUnavailable }
        exporter.videoComposition = picture
        exporter.timeRange = CMTimeRange(start: .zero, duration: EditTime.cm(draft.duration))
        try await exporter.export(to: url, as: .mov)
        try Task.checkCancellation()
        return try await inspect(url, expecting: .video)
    }

    private struct Composition {
        let asset: AVComposition
        let picture: VideoPicture
        let audioTracks: [UUID: CMPersistentTrackID]
    }

    private static func compose(_ draft: Draft, canvas: Canvas, forPreview: Bool = false, holdCadence: Bool = false,
                                rasterCache: PreviewRasterCache = PreviewRasterCache()) async throws -> Composition {
        let duration = draft.duration
        guard duration > 0 else { throw MediaError.emptyTimeline }
        let library = Dictionary(draft.media.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let composition = AVMutableComposition()
        let renderSize = CGSize(width: canvas.width, height: canvas.height)
        var sources: [UUID: Source] = [:]
        var stills: [UUID: CIImage] = [:]
        var layers: [UUID: PictureLayer] = [:]
        var useNativePreview = forPreview && draft.tracks.filter { track in
            track.placements.contains { library[$0.clip.mediaID]?.kind != .aiPlaceholder }
        }.count == 1
        var hasCompound = false
        var nativeTransform: CGAffineTransform?
        var nativeTrack: AVMutableCompositionTrack?
        var lastVideoFrame: Int64 = 0
        var hasStills = false

        func source(for placement: PlacedClip) async throws -> Source {
            let id = placement.clip.mediaID
            if let cached = sources[id] { return cached }
            guard let media = library[id] else { throw MediaError.missingSource("源素材") }
            let source = try await loadSource(media)
            sources[id] = source
            return source
        }

        for track in draft.tracks where !track.placements.isEmpty {
            var video: AVMutableCompositionTrack?
            var videoEnd = CMTime.zero
            for placement in track.placements {
                try Task.checkCancellation()
                let clip = placement.clip
                guard let media = library[clip.mediaID] else { throw MediaError.missingSource("源素材") }
                if media.isCompound { hasCompound = true; useNativePreview = false }
                let layer: PictureLayer
                switch media.kind {
                case .aiPlaceholder:
                    continue
                case .image:
                    guard let url = media.url, FileManager.default.fileExists(atPath: url.path) else {
                        throw MediaError.missingSource(media.fileName)
                    }
                    let image: CIImage
                    if let cached = stills[media.id] {
                        image = cached
                    } else {
                        let limit = forPreview ? 2560 : max(3840, min(7680, max(canvas.width, canvas.height)))
                        guard let bitmap = StillImage.load(url, limit: limit) else { throw MediaError.invalidMedia(media.fileName) }
                        image = CIImage(cgImage: bitmap)
                        stills[media.id] = image
                    }
                    layer = PictureLayer(source: .image(image), clipID: placement.id, position: placement.position,
                                         sourceSize: image.extent.size, sourceTransform: .identity)
                    hasStills = true
                case .text:
                    layer = PictureLayer(source: .text, clipID: placement.id, position: placement.position,
                                         sourceSize: renderSize, sourceTransform: .identity)
                    hasStills = true
                case .video:
                    let source = try await source(for: placement)
                    let range = CMTimeRange(start: EditTime.cm(clip.start), duration: EditTime.cm(clip.sourceDuration))
                    let cursor = EditTime.cm(placement.position)
                    guard let sourceVideo = source.video, source.videoRange.containsTimeRange(range) else {
                        throw MediaError.invalidVideo(media.fileName)
                    }
                    if video == nil {
                        video = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
                    }
                    guard let video else { throw MediaError.exportUnavailable }
                    layer = PictureLayer(source: .video(video.trackID), clipID: placement.id, position: placement.position,
                                         sourceSize: source.size, sourceTransform: source.transform,
                                         replacesBackground: media.aiVideoMode == .picture)
                    if useNativePreview {
                        let transform = layer.fittedTransform(in: renderSize)
                        useNativePreview = cursor == videoEnd
                            && layer.orientedBounds.size == renderSize
                            && media.canvas.frameTicks == canvas.frameTicks
                            && (nativeTransform == nil || nativeTransform == transform)
                        nativeTrack = video
                        nativeTransform = transform
                    }
                    try insert(placement, of: sourceVideo, available: range, into: video, after: &videoEnd)
                    lastVideoFrame = max(lastVideoFrame, placement.end)
                case .audio:
                    throw MediaError.invalidMedia(media.fileName)
                }

                layers[placement.id] = layer
            }
        }

        let audioTracks = try await insertAudioTracks(draft.playbackAudioTracks, into: composition, source: source(for:))

        var timingID: CMPersistentTrackID?
        if holdCadence || hasStills || lastVideoFrame < duration {
            // A single black frame holds the output cadence when there is no camera frame to supply it.
            let name = "TimelineTiming"
            guard let url = Bundle.main.url(forResource: name, withExtension: "mov")
                ?? Bundle.module.url(forResource: name, withExtension: "mov") else { throw MediaError.exportUnavailable }
            let timingAsset = AVURLAsset(url: url)
            defer { withExtendedLifetime(timingAsset) {} }
            guard let timingSource = try await timingAsset.loadTracks(withMediaType: .video).first,
                  let timing = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw MediaError.exportUnavailable
            }
            let range = try await timingSource.load(.timeRange)
            try timing.insertTimeRange(range, of: timingSource, at: .zero)
            timing.scaleTimeRange(CMTimeRange(start: .zero, duration: range.duration), toDuration: EditTime.cm(duration))
            timingID = timing.trackID
            useNativePreview = false
        } else if useNativePreview, let nativeTransform {
            nativeTrack?.preferredTransform = nativeTransform
        } else {
            useNativePreview = false
        }
        let end = try await composition.load(.duration)
        if end < EditTime.cm(duration) {
            composition.insertEmptyTimeRange(CMTimeRange(start: end, end: EditTime.cm(duration)))
        }

        var picture = VideoPicture(canvas: canvas, sourceLayers: layers, nativePreview: useNativePreview,
                                   timingID: timingID, hasCompound: hasCompound, previewRasters: rasterCache)
        picture.updateTiming(from: draft)
        return Composition(asset: composition, picture: picture, audioTracks: audioTracks)
    }

    private static func insertAudioTracks(_ tracks: [TimelineTrack], into composition: AVMutableComposition,
                                          source: (PlacedClip) async throws -> Source) async throws -> [UUID: CMPersistentTrackID] {
        var trackForClip: [UUID: CMPersistentTrackID] = [:]
        var formats: [UUID: AudioSourceFormat] = [:]
        for track in tracks {
            var lanes: [AudioMixLane: (track: AVMutableCompositionTrack, end: CMTime)] = [:]
            for placement in track.placements {
                try Task.checkCancellation()
                let asset = try await source(placement)
                guard let audio = asset.audio else { continue }
                let clip = placement.clip
                let range = CMTimeRange(start: EditTime.cm(clip.start), duration: EditTime.cm(clip.sourceDuration))
                let overlap = range.intersection(asset.audioRange)
                guard overlap.isValid, overlap.duration > .zero else { continue }
                let format: AudioSourceFormat
                if let cached = formats[clip.mediaID] {
                    format = cached
                } else {
                    if let descriptions = try? await audio.load(.formatDescriptions), !descriptions.isEmpty {
                        format = .described(descriptions)
                    } else {
                        try Task.checkCancellation()
                        format = .source(clip.mediaID)
                    }
                    formats[clip.mediaID] = format
                }
                let key = AudioMixLane(format: format, changesPitch: clip.changesPitch)
                var lane: (track: AVMutableCompositionTrack, end: CMTime)
                if let existing = lanes[key] {
                    lane = existing
                } else {
                    guard let newTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
                    else { throw MediaError.exportUnavailable }
                    lane = (newTrack, .zero)
                }
                try insert(placement, of: audio, available: overlap, into: lane.track, after: &lane.end)
                lanes[key] = lane
                trackForClip[placement.id] = lane.track.trackID
            }
        }
        return trackForClip
    }

    private static func insert(_ placement: PlacedClip, of source: AVAssetTrack, available: CMTimeRange,
                               into track: AVMutableCompositionTrack, after end: inout CMTime, origin: Int64 = 0) throws {
        let clip = placement.clip
        for piece in clip.timeMap.segments {
            try Task.checkCancellation()
            let range = CMTimeRange(start: EditTime.cm(clip.start + piece.sourceStart),
                                    end: EditTime.cm(clip.start + piece.sourceEnd))
            let overlap = range.intersection(available)
            guard overlap.isValid, overlap.duration > .zero else { continue }
            let factor = Double(piece.end - piece.start) / Double(piece.sourceEnd - piece.sourceStart)
            let position = placement.position - origin + piece.start
            func target(_ time: CMTime) -> CMTime {
                EditTime.cm(position + Int64((Double(EditTime.ticks(time - range.start)) * factor).rounded()))
            }
            let targetStart = target(overlap.start)
            let targetEnd = target(overlap.end)
            guard targetEnd > targetStart else { continue }
            if targetStart > end {
                track.insertEmptyTimeRange(CMTimeRange(start: end, end: targetStart))
            }
            try track.insertTimeRange(overlap, of: source, at: targetStart)
            if overlap.duration != targetEnd - targetStart {
                track.scaleTimeRange(CMTimeRange(start: targetStart, duration: overlap.duration),
                                     toDuration: targetEnd - targetStart)
            }
            end = targetEnd
        }
    }

    fileprivate static func audioMix(for audioTracks: [TimelineTrack], tracks: [UUID: CMPersistentTrackID]) -> AVAudioMix? {
        guard !tracks.isEmpty else { return nil }
        let mix = AVMutableAudioMix()
        let placementsByTrack = Dictionary(grouping: audioTracks.flatMap(\.placements), by: { tracks[$0.id] })
        mix.inputParameters = placementsByTrack.compactMap { id, placements -> AVAudioMixInputParameters? in
            guard let id else { return nil }
            let parameters = AVMutableAudioMixInputParameters()
            parameters.trackID = id
            if let retimed = placements.first(where: { $0.clip.speed != nil }) {
                parameters.audioTimePitchAlgorithm = retimed.clip.changesPitch ? .varispeed : .spectral
            }
            parameters.audioTapProcessor = AudioGainTap.make(for: placements)
            return parameters
        }
        return mix
    }

    public static func makeExporter(_ video: RenderedVideo, codec: VideoExportCodec? = nil) throws -> AVAssetExportSession {
        let codec = codec ?? .preferred(forFrameDuration: video.videoComposition.frameDuration)
        guard let exporter = AVAssetExportSession(asset: video.asset, presetName: codec.preset),
              exporter.supportedFileTypes.contains(.mp4) else { throw MediaError.codecUnavailable(codec) }
        exporter.videoComposition = video.videoComposition
        exporter.audioMix = video.audioMix
        exporter.timeRange = CMTimeRange(start: .zero, duration: video.duration)
        exporter.shouldOptimizeForNetworkUse = true
        return exporter
    }

    public static func export(_ exporter: AVAssetExportSession, to destination: URL, replacingExisting: Bool = true) async throws {
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(".okut-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try await exporter.export(to: temporary, as: .mp4)
        try Task.checkCancellation()
        try publishMovie(temporary, to: destination, replacingExisting: replacingExisting)
    }

    package static func publishMovie(_ temporary: URL, to destination: URL, replacingExisting: Bool) throws {
        if replacingExisting && FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: destination)
        }
    }

    package static func exportSpeechAudio(_ placement: PlacedClip, from media: Media, to destination: URL) async throws {
        guard placement.clip.duration >= Int64(EditTime.scale) / 10 else { throw SpeechAlignmentError.audioTooShort }
        let source = try await loadSource(media)
        let composition = AVMutableComposition()
        guard let audio = source.audio,
              let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw SpeechAlignmentError.noAudio }
        var end = CMTime.zero
        try insert(placement, of: audio, available: source.audioRange, into: track, after: &end, origin: placement.position)
        guard end > .zero else { throw SpeechAlignmentError.noAudio }
        let mix: AVMutableAudioMix?
        if placement.clip.speed != nil {
            let variableSpeed = AVMutableAudioMix()
            let parameters = AVMutableAudioMixInputParameters(track: track)
            parameters.audioTimePitchAlgorithm = placement.clip.changesPitch ? .varispeed : .spectral
            variableSpeed.inputParameters = [parameters]
            mix = variableSpeed
        } else {
            mix = nil
        }
        try await exportSpeechAudio(composition, duration: placement.clip.duration, mix: mix, to: destination)
    }

    package static func exportSpeechAudio(_ timeline: TimelineSpeechAudio, to destination: URL) async throws {
        guard !timeline.tracks.isEmpty else { throw SpeechAlignmentError.noTimelineAudio }
        guard timeline.duration >= Int64(EditTime.scale) / 10 else { throw SpeechAlignmentError.audioTooShort }
        let composition = AVMutableComposition()
        let library = Dictionary(timeline.media.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var sources: [UUID: Source] = [:]
        let tracks = try await insertAudioTracks(timeline.tracks, into: composition) { placement in
            let id = placement.clip.mediaID
            if let cached = sources[id] { return cached }
            guard let media = library[id] else { throw MediaError.missingSource("源素材") }
            let source = try await loadSource(media)
            sources[id] = source
            return source
        }
        guard !tracks.isEmpty else { throw SpeechAlignmentError.noTimelineAudio }
        try await exportSpeechAudio(composition, duration: timeline.duration,
                                    mix: audioMix(for: timeline.tracks, tracks: tracks), to: destination)
    }

    private static func exportSpeechAudio(_ composition: AVMutableComposition, duration: Int64,
                                          mix: AVAudioMix?, to destination: URL) async throws {
        // Keep the timeline origin and any gaps before speech. There's no need to
        // encode additional silence after the last audio sample on the timeline.
        let target = min(EditTime.cm(duration), try await composition.load(.duration))
        if destination.pathExtension == "pcm" {
            try await writeWhisperPCM(composition, duration: target, mix: mix, to: destination)
            return
        }
        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A),
              exporter.supportedFileTypes.contains(.m4a) else { throw SpeechAlignmentError.audioExportUnavailable }
        exporter.audioMix = mix
        exporter.timeRange = CMTimeRange(start: .zero, duration: target)
        guard mix?.inputParameters.contains(where: { $0.audioTimePitchAlgorithm == .spectral }) == true else {
            try await exporter.export(to: destination, as: .m4a)
            return
        }
        // The audio-only AAC exporter flushes the spectral processor past its
        // requested end. Trim the encoded packets without a second audio encode.
        let encoded = destination.deletingLastPathComponent().appendingPathComponent(".okut-\(UUID()).m4a")
        defer { try? FileManager.default.removeItem(at: encoded) }
        try await exporter.export(to: encoded, as: .m4a)
        try Task.checkCancellation()
        let asset = AVURLAsset(url: encoded)
        if try await asset.load(.duration) <= target {
            try FileManager.default.moveItem(at: encoded, to: destination)
            return
        }
        guard let trim = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw SpeechAlignmentError.audioExportUnavailable
        }
        trim.timeRange = exporter.timeRange
        try await trim.export(to: destination, as: .m4a)
    }

    /// Whisper consumes mono 16 kHz PCM. Use the same edited composition and its presentation clock.
    private static func writeWhisperPCM(_ composition: AVComposition, duration: CMTime,
                                        mix: AVAudioMix?, to url: URL) async throws {
        // Mix at the render clock. On AAC camera tracks the 16 kHz mix output can
        // round each converted packet separately and drift away from the exported sound.
        let rate: Int32 = 48_000
        let tracks = try await composition.loadTracks(withMediaType: .audio)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsNonInterleaved: false
        ])
        output.audioMix = mix
        output.alwaysCopiesSampleData = false
        let reader = try AVAssetReader(asset: composition)
        guard reader.canAdd(output) else { throw SpeechAlignmentError.audioExportUnavailable }
        reader.add(output)
        reader.timeRange = CMTimeRange(start: .zero, duration: duration)
        try Data().write(to: url)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        guard reader.startReading() else { throw reader.error ?? SpeechAlignmentError.audioExportUnavailable }
        defer { if reader.status == .reading { reader.cancelReading() } }
        let limit = duration.convertScale(rate, method: .roundHalfAwayFromZero).value
        guard let inputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(rate), channels: 1, interleaved: true),
              let whisperFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: inputFormat, to: whisperFormat),
              let input = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: 3072),
              let converted = AVAudioPCMBuffer(pcmFormat: whisperFormat, frameCapacity: 4096),
              let samples = input.int16ChannelData?[0], let result = converted.int16ChannelData?[0] else {
            throw SpeechAlignmentError.audioExportUnavailable
        }
        let outputLimit = duration.convertScale(16_000, method: .roundHalfAwayFromZero).value
        var outputCount: Int64 = 0
        func convert(_ buffer: AVAudioPCMBuffer?) throws {
            var pending = buffer
            while true {
                var error: NSError?
                converted.frameLength = 0
                let status = converter.convert(to: converted, error: &error) { _, state in
                    if let next = pending {
                        pending = nil
                        state.pointee = .haveData
                        return next
                    }
                    state.pointee = buffer == nil ? .endOfStream : .noDataNow
                    return nil
                }
                if status == .error { throw error ?? SpeechAlignmentError.audioExportUnavailable }
                let count = min(Int64(converted.frameLength), outputLimit - outputCount)
                if count > 0 {
                    try file.write(contentsOf: Data(bytes: result, count: Int(count) * 2))
                    outputCount += count
                }
                if status != .haveData { return }
            }
        }

        var cursor: Int64 = 0
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let block = sample.dataBuffer else { continue }
            let pts = sample.presentationTimeStamp.convertScale(rate, method: .roundHalfAwayFromZero).value
            let end = min(limit, pts + Int64(sample.numSamples))
            while cursor < end {
                try Task.checkCancellation()
                let boundary = cursor < pts ? min(pts, end) : end
                let count = Int(min(Int64(input.frameCapacity), boundary - cursor))
                input.frameLength = AVAudioFrameCount(count)
                if cursor < pts {
                    samples.update(repeating: 0, count: count)
                } else {
                    let code = CMBlockBufferCopyDataBytes(block, atOffset: Int(cursor - pts) * 2,
                                                         dataLength: count * 2, destination: samples)
                    guard code == noErr else { throw SpeechAlignmentError.audioExportUnavailable }
                }
                try convert(input)
                cursor += Int64(count)
            }
        }
        guard reader.status == .completed, cursor > 0 else {
            throw reader.error ?? SpeechAlignmentError.audioExportUnavailable
        }
        try convert(nil)
    }

    private struct Source {
        let asset: AVURLAsset
        let video: AVAssetTrack?
        let videoRange: CMTimeRange
        let size: CGSize
        let transform: CGAffineTransform
        let audio: AVAssetTrack?
        let audioRange: CMTimeRange
    }

    private static func loadSource(_ media: Media) async throws -> Source {
        guard let url = media.url, FileManager.default.fileExists(atPath: url.path) else {
            throw MediaError.missingSource(media.fileName)
        }
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let audio = try await asset.loadTracks(withMediaType: .audio).first
        let audioRange = try await audio?.load(.timeRange) ?? .invalid
        if media.kind == .audio {
            guard audio != nil else { throw MediaError.invalidMedia(media.fileName) }
            return Source(asset: asset, video: nil, videoRange: .invalid, size: .zero, transform: .identity,
                          audio: audio, audioRange: audioRange)
        }
        guard let video = try await asset.loadTracks(withMediaType: .video).first else {
            throw MediaError.invalidVideo(media.fileName)
        }
        let (range, size, transform) = try await video.load(.timeRange, .naturalSize, .preferredTransform)
        return Source(asset: asset, video: video, videoRange: range, size: size, transform: transform, audio: audio, audioRange: audioRange)
    }

}

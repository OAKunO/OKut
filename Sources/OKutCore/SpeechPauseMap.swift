import Foundation

/// Quiet intervals in the uncut input's playback clock. A missing map in an older draft
/// means the audio has not been measured yet.
package struct SpeechPauseMap: Codable, Equatable, Sendable {
    let quiet: [Range<Int64>]
    private static let currentRevision = 3
    private let revision: Int?
    var isCurrent: Bool { revision == Self.currentRevision }

    init(quiet: [Range<Int64>]) {
        self.quiet = quiet
        revision = Self.currentRevision
    }

    static let minimum: Int64 = 18_000  // 300 ms of measured quiet
    // Extra source handles where the user deselected words and a phoneme can straddle the estimate.
    static let tail: Int64 = 10_800
    static let head: Int64 = 6_000
    // In measured pauses the audio itself already establishes the release and attack.
    private static let quietTail: Int64 = 900  // 15 ms after release, before frame rounding
    private static let quietHead: Int64 = 1_200  // 20 ms before attack

    package init(samplesAt16k: [[Int]], duration: Int64) throws {
        var previous = 0
        var pauses: [Range<Int64>] = []
        let limit = Int(ceil(EditTime.seconds(duration) * 16_000)) + 1
        for pair in samplesAt16k {
            guard pair.count == 2, pair[0] >= previous, pair[1] > pair[0], pair[1] <= limit else {
                throw SpeechAlignmentError.invalidAlignment
            }
            previous = pair[1]
            let start = min(duration, Int64(pair[0]) * Int64(EditTime.scale) / 16_000)
            let end = min(duration, Int64(pair[1]) * Int64(EditTime.scale) / 16_000)
            if start < end { pauses.append(start..<end) }
        }
        self.init(quiet: pauses)
    }

    private func firstPause(endingAfter time: Int64) -> Int {
        var lo = 0, hi = quiet.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if quiet[mid].upperBound <= time { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    /// Keep handles only around actual sound. A selection wholly inside a pause yields no clip.
    func audiblePieces(in bounds: Range<Int64>, origin: Int64, grid: FrameGrid) -> [Range<Int64>] {
        var cursor = bounds.lowerBound
        var pieces: [Range<Int64>] = []
        func appendSound(until end: Int64) {
            guard cursor < end else { return }
            let a = max(bounds.lowerBound, grid.atOrBefore(origin + max(bounds.lowerBound, cursor - Self.quietHead)) - origin)
            let b = min(bounds.upperBound, grid.atOrAfter(origin + min(bounds.upperBound, end + Self.quietTail)) - origin)
            if let last = pieces.last, last.upperBound >= a {
                pieces[pieces.count - 1] = last.lowerBound..<max(last.upperBound, b)
            } else { pieces.append(a..<b) }
        }
        for pause in quiet[firstPause(endingAfter: cursor)...] {
            if pause.lowerBound >= bounds.upperBound { break }
            appendSound(until: pause.lowerBound)
            cursor = min(bounds.upperBound, pause.upperBound)
        }
        appendSound(until: bounds.upperBound)
        return pieces
    }

    /// Recover the release of a word whose estimated end falls before a nearby acoustic pause.
    func guardedEnd(after end: Int64, before limit: Int64) -> Int64 {
        let i = firstPause(endingAfter: end)
        if i < quiet.count, quiet[i].lowerBound >= end, quiet[i].lowerBound - end <= 33_000 {
            return min(limit, quiet[i].lowerBound + Self.quietTail)
        }
        return min(limit, end + Self.tail)
    }

    package static func measure(_ input: SpeechCutInput, media: Media?, cached: AudioWaveform?) async throws -> Self {
        switch input {
        case .clip(let source):
            guard let media else { throw MediaError.missingSource("口播音频") }
            let wave: AudioWaveform
            if let cached, cached.hasMeasuredPower { wave = cached } else { wave = await MediaEngine.waveform(for: media) }
            let clip = source.audio.placement.clip
            let map = clip.timeMap
            return try analyze(wave, duration: clip.duration, media: media) { clip.start + map.sourceOffset(at: Double($0)) }
        case .timeline(let timeline):
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("OKut-pause-" + UUID().uuidString + ".m4a")
            defer { try? FileManager.default.removeItem(at: url) }
            try await MediaEngine.exportSpeechAudio(timeline.mix, to: url)
            let media = try await MediaEngine.inspect(url)
            let wave = await MediaEngine.waveform(for: media)
            return try analyze(wave, duration: min(timeline.duration, media.duration), media: media) { media.start + $0 }
        }
    }

    static func analyze(_ wave: AudioWaveform, duration: Int64, media: Media, sourceTime: (Int64) -> Int64) throws -> Self {
        try Task.checkCancellation()
        guard wave.hasMeasuredPower, duration > 0, media.duration > 0 else { throw MediaError.invalidMedia(media.fileName) }
        let step: Int64 = 1_200 // 20 ms, measured after playback-speed mapping
        var levels: [Double] = []
        var cursor: Int64 = 0
        var from = Double(sourceTime(0) - media.start) / Double(media.duration)
        while cursor < duration {
            if levels.count.isMultiple(of: 1024) { try Task.checkCancellation() }
            cursor = min(duration, cursor + step)
            let to = Double(sourceTime(cursor) - media.start) / Double(media.duration)
            levels.append(wave.rms(from: from, to: to))
            from = to
        }
        let ordered = levels.sorted()
        let reference = max(ordered[(ordered.count - 1) * 90 / 100], ordered[(ordered.count - 1) * 98 / 100] * 0.45)
        let low = min(0.009, reference * 0.065)
        let high = min(0.018, reference * 0.13)
        var quiet: [Range<Int64>] = []
        var quietStart: Int64 = 0
        var i = 0
        while i < levels.count {
            guard levels[i] > low else { i += 1; continue }
            let first = i
            var strongWindows = 0
            while i < levels.count, levels[i] > low {
                if levels[i] > high { strongWindows += 1 }
                i += 1
            }
            // A brief click inside a wordless pause does not earn a clip plus two
            // handles. Keep sustained soft sounds and shorter voiced syllables.
            let windows = i - first
            guard windows >= 10 || (windows >= 3 && strongWindows >= 2) else { continue }
            let soundStart = Int64(first) * step
            if soundStart - quietStart >= minimum { quiet.append(quietStart..<soundStart) }
            quietStart = min(duration, Int64(i) * step)
        }
        if duration - quietStart >= minimum { quiet.append(quietStart..<duration) }
        return Self(quiet: quiet)
    }
}

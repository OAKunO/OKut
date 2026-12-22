import Foundation

public struct ClipSpeed: Codable, Equatable, Sendable {
    public static let range = 0.1...10.0
    package static let arrowStep = 0.1
    public var rate = Keyframed(1.0)
    public private(set) var sourceDuration: Int64

    init(sourceDuration: Int64, rate: Keyframed<Double> = Keyframed(1.0)) {
        self.sourceDuration = sourceDuration
        self.rate = rate
    }

    public func value(at sourceTime: Int64) -> Double {
        Self.bounded(rate.value(at: sourceTime))
    }

    static func bounded(_ value: Double) -> Double {
        value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : 1
    }

    mutating func trim(leading: Int64, duration: Int64) {
        sourceDuration = duration
        if leading != 0 { rate.remapKeys { $0 - leading } }
    }

    func split(at time: Int64) -> (Self, Self) {
        let (left, right) = rate.split(at: time)
        return (Self(sourceDuration: time, rate: left),
                Self(sourceDuration: sourceDuration - time, rate: right))
    }
}

public struct ClipTimeMap {
    public struct Segment {
        public let sourceStart: Int64
        public let sourceEnd: Int64
        public let start: Int64
        public let end: Int64
    }

    public let segments: [Segment]
    public let duration: Int64

    init(sourceDuration: Int64, speed: ClipSpeed?, duration: Int64? = nil) {
        guard sourceDuration > 0 else {
            segments = []
            self.duration = 0
            return
        }
        let bounds = [0] + (speed?.rate.keys.map(\.time).filter { 0 < $0 && $0 < sourceDuration } ?? []) + [sourceDuration]
        var points: [(source: Int64, output: Double)] = []
        var total = 0.0
        for (start, end) in zip(bounds, bounds.dropFirst()) {
            let firstRate = speed?.value(at: start) ?? 1
            let lastRate = speed?.value(at: end) ?? 1
            let steps = firstRate == lastRate ? 1 : min(96, max(4, Int(ceil(Double(end - start) / 6000))))
            var previous = start
            for index in 1...steps {
                let next = start + (end - start) * Int64(index) / Int64(steps)
                guard next > previous else { continue }
                let a = speed?.value(at: previous) ?? 1
                let b = speed?.value(at: previous + (next - previous) / 2) ?? 1
                let c = speed?.value(at: next) ?? 1
                total += Double(next - previous) * (1 / a + 4 / b + 1 / c) / 6
                points.append((next, total))
                previous = next
            }
        }
        let length = max(1, duration ?? Int64(total.rounded()))
        self.duration = length
        var lastStart: Int64 = 0
        var lastSource: Int64 = 0
        var pieces: [Segment] = []
        for point in points {
            let end = point.source == sourceDuration ? length : min(length - 1, Int64((point.output / total * Double(length)).rounded()))
            guard end > lastStart else { continue }
            pieces.append(Segment(sourceStart: lastSource, sourceEnd: point.source, start: lastStart, end: end))
            lastStart = end
            lastSource = point.source
        }
        segments = pieces
    }

    func sourcePosition(at timelineTime: Double) -> Double {
        interpolate(timelineTime, end: \.end, from: \.start, to: \.sourceStart, targetEnd: \.sourceEnd)
    }

    func timelinePosition(at sourceTime: Double) -> Double {
        interpolate(sourceTime, end: \.sourceEnd, from: \.sourceStart, to: \.start, targetEnd: \.end)
    }

    public func sourceOffset(at timelineTime: Double) -> Int64 {
        Int64(sourcePosition(at: timelineTime).rounded())
    }

    public func timelineOffset(at sourceTime: Int64) -> Int64 {
        Int64(timelinePosition(at: Double(sourceTime)).rounded())
    }

    private func interpolate(_ time: Double, end: KeyPath<Segment, Int64>, from: KeyPath<Segment, Int64>,
                             to: KeyPath<Segment, Int64>, targetEnd: KeyPath<Segment, Int64>) -> Double {
        guard !segments.isEmpty else { return time }
        var low = 0
        var high = segments.count - 1
        while low < high {
            let middle = (low + high) / 2
            if Double(segments[middle][keyPath: end]) < time { low = middle + 1 } else { high = middle }
        }
        let segment = segments[low]
        let fraction = (time - Double(segment[keyPath: from])) / Double(segment[keyPath: end] - segment[keyPath: from])
        return Double(segment[keyPath: to]) + fraction * Double(segment[keyPath: targetEnd] - segment[keyPath: to])
    }
}

/// Clip envelopes keep linear amplitude on disk and in the mix. Only the controls use decibels.
package enum ClipGain {
    package static let maximumDB = 50.0
    package static let maximum = pow(10.0, maximumDB / 20)
    package static let unityPosition = 0.4

    package static func linear(decibels: Double) -> Double {
        guard !decibels.isNaN else { return 1 }
        return pow(10, min(maximumDB, decibels) / 20)
    }

    package static func decibels(linear: Double) -> Double {
        linear > 0 ? 20 * log10(min(linear, maximum)) : -.infinity
    }

    // Below unity, a fourth-power taper reaches exact silence and leaves room for fine gain changes.
    package static func decibels(at position: Double) -> Double {
        let p = min(1, max(0, position))
        guard p > 0 else { return -.infinity }
        if p < unityPosition { return 80 * log10(p / unityPosition) }
        return maximumDB * (p - unityPosition) / (1 - unityPosition)
    }

    package static func position(for decibels: Double) -> Double {
        if decibels < 0 { return unityPosition * pow(10, decibels / 80) }
        return unityPosition + (1 - unityPosition) * min(decibels, maximumDB) / maximumDB
    }

    package static func label(_ decibels: Double) -> String {
        guard decibels.isFinite else { return "−∞" }
        let rounded = (decibels * 10).rounded() / 10
        guard rounded != 0 else { return "0" }
        return (rounded > 0 ? "+" : "") + rounded.formatted(.number.grouping(.never).precision(.fractionLength(0...1)))
    }
}

public struct ClipAudio: Codable, Equatable, Sendable {
    public var volume = Keyframed(1.0)
    private var fadeIn: Fade?
    private var fadeOut: Fade?

    private struct Fade: Codable, Equatable, Sendable {
        var start: Int64
        var end: Int64

        func strength(at time: Int64) -> Double {
            min(1, max(0, Double(time - start) / Double(end - start)))
        }
    }

    public init() {}

    public func fadeDuration(leading: Bool, within duration: Int64) -> Int64 {
        guard let fade = leading ? fadeIn : fadeOut else { return 0 }
        return max(0, min(duration, fade.end) - max(0, fade.start))
    }

    public mutating func setFade(leading: Bool, length: Int64, within duration: Int64) {
        let length = min(duration, max(0, length))
        if leading {
            fadeIn = length > 0 ? Fade(start: 0, end: length) : nil
        } else {
            fadeOut = length > 0 ? Fade(start: duration - length, end: duration) : nil
        }
    }

    public func level(at time: Int64) -> Double {
        let gain = min(ClipGain.maximum, max(0, volume.value(at: time)))
        return gain * (fadeIn?.strength(at: time) ?? 1) * (1 - (fadeOut?.strength(at: time) ?? 0))
    }

    func mixPoints(duration: Int64) -> [Int64] {
        let cuts = volume.keys.map(\.time) + [fadeIn?.start, fadeIn?.end, fadeOut?.start, fadeOut?.end].compactMap { $0 }
        let sorted = [0] + Set(cuts.filter { 0 < $0 && $0 < duration }).sorted() + [duration]
        return sorted.dropLast().enumerated().flatMap { index, start -> [Int64] in
            let end = sorted[index + 1]
            let steps = fadeIn != nil || fadeOut != nil || volume.keys.count > 1 ? min(16, end - start) : 1
            return (0..<steps).map { start + (end - start) * $0 / steps }
        } + [duration]
    }

    mutating func shift(by delta: Int64) {
        volume.remapKeys { $0 + delta }
        fadeIn?.start += delta
        fadeIn?.end += delta
        fadeOut?.start += delta
        fadeOut?.end += delta
    }

    mutating func resizeTrailing(from duration: Int64, to end: Int64) {
        guard fadeOut?.end == duration else { return }
        fadeOut?.start += end - duration
        fadeOut?.end = end
    }

    func split(at time: Int64) -> (Self, Self) {
        var left = self
        var right = self
        right.shift(by: -time)
        (left.volume, right.volume) = volume.split(at: time)
        return (left, right)
    }
}

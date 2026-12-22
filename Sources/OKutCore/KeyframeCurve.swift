import Foundation

public enum KeyframePreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case linear, easeIn, easeOut, easeInOut, cubicIn, cubicOut, cubicInOut
    public var id: Self { self }

    public var curve: KeyframeCurve {
        switch self {
        case .linear: return KeyframeCurve(x1: 1 / 3, y1: 1 / 3, x2: 2 / 3, y2: 2 / 3)
        case .easeIn: return KeyframeCurve(x1: 0.42, y1: 0, x2: 1, y2: 1)
        case .easeOut: return KeyframeCurve(x1: 0, y1: 0, x2: 0.58, y2: 1)
        case .easeInOut: return KeyframeCurve(x1: 0.42, y1: 0, x2: 0.58, y2: 1)
        case .cubicIn: return KeyframeCurve(x1: 1 / 3, y1: 0, x2: 2 / 3, y2: 0)
        case .cubicOut: return KeyframeCurve(x1: 1 / 3, y1: 1, x2: 2 / 3, y2: 1)
        case .cubicInOut: return KeyframeCurve(x1: 0.65, y1: 0, x2: 0.35, y2: 1)
        }
    }
}

public struct KeyframeCurve: Codable, Equatable, Sendable {
    public let x1: Double
    public let y1: Double
    public let x2: Double
    public let y2: Double

    public init(x1: Double, y1: Double, x2: Double, y2: Double) {
        self.x1 = x1
        self.y1 = y1
        self.x2 = x2
        self.y2 = y2
    }

    public var isLinear: Bool { x1 == y1 && x2 == y2 }

    public func progress(at time: Double) -> Double {
        guard time > 0 else { return 0 }
        guard time < 1 else { return 1 }
        if isLinear { return time }
        return coordinate(parameter(at: time), y1, y2)
    }

    private func parameter(at time: Double) -> Double {
        var lower = 0.0
        var upper = 1.0
        for _ in 0..<24 {
            let mid = (lower + upper) / 2
            if coordinate(mid, x1, x2) < time { lower = mid } else { upper = mid }
        }
        return (lower + upper) / 2
    }

    private func coordinate(_ t: Double, _ p1: Double, _ p2: Double) -> Double {
        let inverse = 1 - t
        return 3 * inverse * inverse * t * p1 + 3 * inverse * t * t * p2 + t * t * t
    }

    // Normalize both axes after splitting so subdividing a segment retains its original motion.
    func split(at time: Double) -> (Self?, Self?) {
        guard !isLinear else { return (nil, nil) }
        let t = parameter(at: time)
        let a = SIMD2(x1, y1) * t
        let b = SIMD2(x1, y1) * (1 - t) + SIMD2(x2, y2) * t
        let c = SIMD2(x2, y2) * (1 - t) + SIMD2(repeating: t)
        let d = a * (1 - t) + b * t
        let e = b * (1 - t) + c * t
        let end = SIMD2<Double>(time, coordinate(t, y1, y2))
        let rest = SIMD2<Double>(repeating: 1) - end
        func curve(_ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Self {
            Self(x1: a.x, y1: a.y, x2: b.x, y2: b.y)
        }
        let left = end.y > 0 ? curve(a / end, d / end) : nil
        let right = rest.y > 0 ? curve((e - end) / rest, (c - end) / rest) : nil
        return (left, right)
    }
}

extension KeyframePreset {
    package var title: String {
        switch self {
        case .linear: return "线性"
        case .easeIn: return "缓入"
        case .easeOut: return "缓出"
        case .easeInOut: return "缓入缓出"
        case .cubicIn: return "三次方缓入"
        case .cubicOut: return "三次方缓出"
        case .cubicInOut: return "三次方缓入缓出"
        }
    }
}

import Foundation

public enum GradeParameter: String, CaseIterable, Codable, Sendable {
    case temperature, tint, saturation, vibrance
    case brightness, contrast, highlights, shadows, whites, blacks, brilliance
    case sharpen, clarity, grain, fade, vignette
    case lutIntensity

    package var title: String {
        switch self {
        case .temperature: return "色温"
        case .tint: return "色调"
        case .saturation: return "饱和度"
        case .vibrance: return "自然饱和度"
        case .brightness: return "亮度"
        case .contrast: return "对比度"
        case .highlights: return "高光"
        case .shadows: return "阴影"
        case .whites: return "白色"
        case .blacks: return "黑色"
        case .brilliance: return "光感"
        case .sharpen: return "锐化"
        case .clarity: return "清晰"
        case .grain: return "颗粒"
        case .fade: return "褪色"
        case .vignette: return "暗角"
        case .lutIntensity: return "LUT 强度"
        }
    }

    package var range: ClosedRange<Double> {
        switch self {
        case .sharpen, .clarity, .grain, .fade, .lutIntensity: return 0...100
        default: return -100...100
        }
    }

    package var neutral: Double { self == .lutIntensity ? 100 : 0 }
    package static let adjustments = allCases.filter { $0 != .lutIntensity }
}

package struct ColorGrade: Equatable, Codable, Sendable {
    package var enabled = true
    package var lut: ColorLUT?
    private var parameters: [String: Keyframed<Double>] = [:]

    package init() {}

    package subscript(_ parameter: GradeParameter) -> Keyframed<Double> {
        get { parameters[parameter.rawValue] ?? Keyframed(parameter.neutral) }
        set {
            parameters[parameter.rawValue] = newValue == Keyframed(parameter.neutral) ? nil : newValue
        }
    }

    package mutating func removeLUT() {
        lut = nil
        self[.lutIntensity] = Keyframed(GradeParameter.lutIntensity.neutral)
    }

    var affectsPicture: Bool {
        guard enabled else { return false }
        return (lut != nil && self[.lutIntensity].differs(from: 0)) || parameters.contains { key, value in
            key != GradeParameter.lutIntensity.rawValue && value.differs(from: 0)
        }
    }

    func split(at time: Int64) -> (Self, Self) {
        var left = self, right = self
        for (name, track) in parameters where !track.keys.isEmpty {
            (left.parameters[name], right.parameters[name]) = track.split(at: time)
        }
        return (left, right)
    }

    mutating func remapKeys(_ map: (Int64) -> Int64) {
        for name in Array(parameters.keys) { parameters[name]?.remapKeys(map) }
    }
}

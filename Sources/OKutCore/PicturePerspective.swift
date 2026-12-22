import CoreGraphics
import Foundation
import simd

public enum TiltAxis: String, CaseIterable, Sendable {
    case tiltHorizontal, tiltVertical

    package var title: String { self == .tiltHorizontal ? "左右倾斜" : "上下倾斜" }
}

public enum PerspectivePin: String, CaseIterable, Sendable {
    case pinTopLeft, pinTopRight, pinBottomLeft, pinBottomRight

    package var title: String {
        switch self {
        case .pinTopLeft: "左上"
        case .pinTopRight: "右上"
        case .pinBottomLeft: "左下"
        case .pinBottomRight: "右下"
        }
    }

    var unit: CGPoint {
        CGPoint(x: self == .pinTopLeft || self == .pinBottomLeft ? 0 : 1,
                y: self == .pinTopLeft || self == .pinTopRight ? 0 : 1)
    }
}

package struct PicturePerspective: Codable, Equatable, Sendable {
    package static let angleRange = -85.0...85.0
    private var tiltHorizontal = Keyframed(0.0)
    private var tiltVertical = Keyframed(0.0)
    // Corrections in normalized clip coordinates keep pins attached under scaling, rotation and canvas resizing.
    private var offsets: [String: Keyframed<PicturePosition>] = [:]

    package init() {}

    package subscript(axis: TiltAxis) -> Keyframed<Double> {
        get { axis == .tiltHorizontal ? tiltHorizontal : tiltVertical }
        set {
            if axis == .tiltHorizontal { tiltHorizontal = newValue } else { tiltVertical = newValue }
        }
    }

    package subscript(pin: PerspectivePin) -> Keyframed<PicturePosition> {
        get { offsets[pin.rawValue] ?? Keyframed(PicturePosition()) }
        set { offsets[pin.rawValue] = newValue == Keyframed(PicturePosition()) ? nil : newValue }
    }

    package var affectsPicture: Bool {
        tiltHorizontal.differs(from: 0) || tiltVertical.differs(from: 0) || offsets.values.contains { $0.differs(from: .init()) }
    }

    func split(at time: Int64) -> (Self, Self) {
        var left = Self(), right = Self()
        for axis in TiltAxis.allCases { (left[axis], right[axis]) = self[axis].split(at: time) }
        for pin in PerspectivePin.allCases { (left[pin], right[pin]) = self[pin].split(at: time) }
        return (left, right)
    }

    mutating func remapKeys(_ map: (Int64) -> Int64) {
        for axis in TiltAxis.allCases { self[axis].remapKeys(map) }
        for pin in PerspectivePin.allCases { self[pin].remapKeys(map) }
    }
}

package struct PerspectiveGeometry {
    let transform: CGAffineTransform
    let size: CGSize
    let yaw: Double
    let pitch: Double

    private func tilted(_ pin: PerspectivePin) -> CGPoint {
        let x = (pin.unit.x - 0.5) * size.width, y = (pin.unit.y - 0.5) * size.height
        let z = -x * sin(yaw)
        let depth = z * cos(pitch) - y * sin(pitch)
        let scale = 1 / (1 - depth / max(size.width, size.height))
        return CGPoint(x: 0.5 + x * cos(yaw) * scale / size.width,
                       y: 0.5 + (y * cos(pitch) + z * sin(pitch)) * scale / size.height)
    }

    package func point(_ pin: PerspectivePin, offset: PicturePosition) -> CGPoint {
        let base = tilted(pin)
        return CGPoint(x: base.x + offset.x, y: base.y + offset.y).applying(transform)
    }

    package func offset(_ pin: PerspectivePin, for point: CGPoint) -> PicturePosition {
        let unit = point.applying(transform.inverted()), base = tilted(pin)
        return PicturePosition(x: unit.x - base.x, y: unit.y - base.y)
    }
}

extension VideoAdjustments {
    package func perspectiveGeometry(at time: Int64, source: CGSize, canvas: CGSize) -> PerspectiveGeometry {
        let values = sample(at: time)
        return PerspectiveGeometry(transform: values.previewTransform(source: source, canvas: canvas),
                                   size: values.size(source: source, canvas: canvas),
                                   yaw: perspective[.tiltHorizontal].value(at: time) * .pi / 180,
                                   pitch: perspective[.tiltVertical].value(at: time) * .pi / 180)
    }

    package func quad(at time: Int64, source: CGSize, canvas: CGSize) -> PerspectiveQuad {
        let geometry = perspectiveGeometry(at: time, source: source, canvas: canvas)
        return PerspectiveQuad { geometry.point($0, offset: perspective[$0].value(at: time)) }
    }
}

package struct PerspectiveQuad {
    package let topLeft, topRight, bottomLeft, bottomRight: CGPoint
    init(_ point: (PerspectivePin) -> CGPoint) {
        topLeft = point(.pinTopLeft); topRight = point(.pinTopRight)
        bottomLeft = point(.pinBottomLeft); bottomRight = point(.pinBottomRight)
    }

    package subscript(pin: PerspectivePin) -> CGPoint {
        switch pin {
        case .pinTopLeft: topLeft
        case .pinTopRight: topRight
        case .pinBottomLeft: bottomLeft
        case .pinBottomRight: bottomRight
        }
    }

    package var perimeter: [CGPoint] { [topLeft, topRight, bottomRight, bottomLeft] }

    // A single finite projective plane exists when all four corners wind in the same direction.
    package var isConvex: Bool {
        let p = perimeter
        let turns = (0..<4).map { i in Self.cross(p[i], p[(i+1)%4], p[(i+2)%4]) }
        return turns.allSatisfy { $0 > 1e-7 } || turns.allSatisfy { $0 < -1e-7 }
    }

    static func cross(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint) -> Double {
        (b.x-a.x)*(c.y-a.y) - (b.y-a.y)*(c.x-a.x)
    }

    package func inverseProjection() -> simd_double3x3? {
        guard isConvex else { return nil }
        func xy(_ p: CGPoint) -> SIMD2<Double> { SIMD2(p.x, p.y) }
        let a = xy(topLeft), b = xy(topRight), c = xy(bottomLeft), d = xy(bottomRight)
        let delta = a - b - c + d
        let weights = simd_inverse(simd_double2x2(columns: (b-d, c-d))) * delta
        let bx = b * (1 + weights.x) - a, cy = c * (1 + weights.y) - a
        return simd_inverse(simd_double3x3(columns: (SIMD3(bx, weights.x), SIMD3(cy, weights.y), SIMD3(a, 1))))
    }
}

extension PerspectiveQuad {
    // Concave quads use the interior diagonal. Crossed corners fold into two affine triangles.
    package var triangles: [[PerspectivePin]] {
        let first = Self.cross(topLeft, topRight, bottomRight) * Self.cross(topLeft, bottomRight, bottomLeft)
        let other = Self.cross(topLeft, topRight, bottomLeft) * Self.cross(topRight, bottomRight, bottomLeft)
        if first <= 0 && other > 0 {
            return [[.pinTopRight, .pinTopLeft, .pinBottomLeft], [.pinTopRight, .pinBottomRight, .pinBottomLeft]]
        }
        return [[.pinTopLeft, .pinTopRight, .pinBottomRight], [.pinTopLeft, .pinBottomLeft, .pinBottomRight]]
    }

    package func foldedSourcePoint(at point: CGPoint) -> CGPoint? {
        for pins in triangles.reversed() {
            let a = self[pins[0]], b = self[pins[1]], c = self[pins[2]]
            let det = Self.cross(a,b,c)
            guard abs(det) > 1e-7 else { continue }
            let u = Self.cross(a,point,c) / det, v = Self.cross(a,b,point) / det
            guard u >= 0, v >= 0, u+v <= 1 else { continue }
            let s = pins[0].unit, t = pins[1].unit, r = pins[2].unit
            return CGPoint(x: s.x + u*(t.x-s.x) + v*(r.x-s.x), y: s.y + u*(t.y-s.y) + v*(r.y-s.y))
        }
        return nil
    }
}

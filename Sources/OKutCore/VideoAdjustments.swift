import CoreImage
import Foundation

public protocol KeyframeValue: Codable, Equatable, Sendable {
    func interpolated(to other: Self, fraction: Double) -> Self
}

extension Double: KeyframeValue {
    public func interpolated(to other: Double, fraction: Double) -> Double {
        self + (other - self) * fraction
    }
}

public struct Keyframed<Value: KeyframeValue>: Codable, Equatable, Sendable {
    public struct Key: Codable, Equatable, Sendable {
        public let time: Int64
        public fileprivate(set) var value: Value
        public fileprivate(set) var outgoing: KeyframeCurve? = nil
    }

    public private(set) var base: Value
    public private(set) var keys: [Key] = []

    public init(_ base: Value) { self.base = base }

    func differs(from value: Value) -> Bool {
        keys.isEmpty ? base != value : keys.contains { $0.value != value }
    }

    public func value(at time: Int64) -> Value {
        guard let first = keys.first, let last = keys.last else { return base }
        if time <= first.time { return first.value }
        if time >= last.time { return last.value }
        let upper = upperBound(for: time)
        let left = keys[upper - 1]
        let right = keys[upper]
        let fraction = Double(time - left.time) / Double(right.time - left.time)
        return left.value.interpolated(to: right.value, fraction: left.outgoing?.progress(at: fraction) ?? fraction)
    }

    public mutating func edit(_ value: Value, at time: Int64) {
        if keys.isEmpty {
            base = value
        } else {
            setKey(at: time, enabled: true)
            keys[upperBound(for: time) - 1].value = value
        }
    }

    public mutating func setKey(at time: Int64, enabled: Bool) {
        let index = upperBound(for: time)
        let exists = index > 0 && keys[index - 1].time == time
        if enabled && !exists {
            var key = Key(time: time, value: value(at: time))
            if index > 0 && index < keys.count, let outgoing = keys[index - 1].outgoing {
                let start = keys[index - 1].time
                let (left, right) = outgoing.split(at: Double(time - start) / Double(keys[index].time - start))
                keys[index - 1].outgoing = left
                key.outgoing = right
            }
            keys.insert(key, at: index)
        } else if !enabled && exists {
            let removed = keys.remove(at: index - 1)
            if keys.isEmpty { base = removed.value }
            if index > keys.count, !keys.isEmpty { keys[keys.count - 1].outgoing = nil }
        }
    }

    public var segments: [KeyframeSegment] {
        zip(keys, keys.dropFirst()).map { KeyframeSegment(start: $0.time, end: $1.time, curve: $0.outgoing) }
    }

    public mutating func setCurve(_ curve: KeyframeCurve, from start: Int64, to end: Int64) {
        let next = upperBound(for: start)
        guard next > 0, next < keys.count, keys[next - 1].time == start, keys[next].time == end else { return }
        keys[next - 1].outgoing = curve.isLinear ? nil : curve
    }

    private func upperBound(for time: Int64) -> Int {
        var lower = 0
        var upper = keys.count
        while lower < upper {
            let mid = lower + (upper - lower) / 2
            if keys[mid].time <= time { lower = mid + 1 } else { upper = mid }
        }
        return lower
    }

    func split(at time: Int64) -> (Self, Self) {
        guard !keys.isEmpty else { return (self, self) }
        var partition = self
        partition.setKey(at: time, enabled: true)
        var left = Self(base)
        left.keys = partition.keys.filter { $0.time <= time }
        var right = Self(base)
        right.keys = partition.keys.filter { $0.time >= time }.map {
            Key(time: $0.time - time, value: $0.value, outgoing: $0.outgoing)
        }
        return (left, right)
    }

    mutating func remapKeys(_ map: (Int64) -> Int64) {
        let original = keys
        keys.removeAll(keepingCapacity: true)
        for key in original {
            let time = map(key.time)
            let remapped = Key(time: time, value: key.value, outgoing: key.outgoing)
            if keys.last?.time == time { keys[keys.count - 1] = remapped } else { keys.append(remapped) }
        }
    }
}

public struct PicturePosition: KeyframeValue {
    public var x: Double = 0
    public var y: Double = 0

    public init(x: Double = 0, y: Double = 0) { self.x = x; self.y = y }

    /// The inspector measures up from the canvas centre. Stored positions use top-left canvas coordinates.
    package var inspectorY: Double {
        get { y == 0 ? 0 : -y }
        set { y = newValue == 0 ? 0 : -newValue }
    }

    public func interpolated(to other: Self, fraction: Double) -> Self {
        Self(x: x.interpolated(to: other.x, fraction: fraction), y: y.interpolated(to: other.y, fraction: fraction))
    }
}

public enum PictureCorner: String, CaseIterable, Identifiable {
    case all, topLeft, topRight, bottomLeft, bottomRight
    public var id: Self { self }
}

public struct PictureCorners: KeyframeValue {
    public var topLeft: Double = 0
    public var topRight: Double = 0
    public var bottomLeft: Double = 0
    public var bottomRight: Double = 0

    public subscript(corner: PictureCorner) -> Double {
        get {
            switch corner {
            case .all: return (topLeft + topRight + bottomLeft + bottomRight) / 4
            case .topLeft: return topLeft
            case .topRight: return topRight
            case .bottomLeft: return bottomLeft
            case .bottomRight: return bottomRight
            }
        }
        set {
            switch corner {
            case .all:
                topLeft = newValue
                topRight = newValue
                bottomLeft = newValue
                bottomRight = newValue
            case .topLeft: topLeft = newValue
            case .topRight: topRight = newValue
            case .bottomLeft: bottomLeft = newValue
            case .bottomRight: bottomRight = newValue
            }
        }
    }

    public func interpolated(to other: Self, fraction: Double) -> Self {
        Self(topLeft: topLeft.interpolated(to: other.topLeft, fraction: fraction),
             topRight: topRight.interpolated(to: other.topRight, fraction: fraction),
             bottomLeft: bottomLeft.interpolated(to: other.bottomLeft, fraction: fraction),
             bottomRight: bottomRight.interpolated(to: other.bottomRight, fraction: fraction))
    }
}

public enum PictureChannel: CaseIterable, Hashable {
    case width, height, position, rotation, corners, opacity, blur
    case tilt(TiltAxis), pin(PerspectivePin)
    case grade(GradeParameter)

    public static let allCases: [Self] = [.width, .height, .position, .rotation, .corners, .opacity, .blur]
        + TiltAxis.allCases.map(Self.tilt) + PerspectivePin.allCases.map(Self.pin)
        + GradeParameter.allCases.map(Self.grade)
}

public struct KeyframeSegment: Equatable {
    public let start: Int64
    public let end: Int64
    public let curve: KeyframeCurve?
}

public struct VideoAdjustments: Codable, Equatable, Sendable {
    public static let scaleRange = 1.0...500.0
    public static let positionRange = -100_000.0...100_000.0
    public static let rotationRange = -3600.0...3600.0
    public static let cornerRange = 0.0...8192.0
    public static let blurRange = 0.0...100.0
    public static let opacityRange = 0.0...100.0

    public var width = Keyframed(100.0)
    public var height = Keyframed(100.0)
    public var position = Keyframed(PicturePosition())
    public var rotation = Keyframed(0.0)
    public var corners = Keyframed(PictureCorners())
    public var keepsAspectRatio = true
    public var chromaKey: ChromaKeySettings?
    package var mask: VideoMaskSettings?
    private var storedPerspective: PicturePerspective?
    package var perspective: PicturePerspective {
        get { storedPerspective ?? PicturePerspective() }
        set { storedPerspective = newValue == PicturePerspective() ? nil : newValue }
    }
    private var storedGrade: ColorGrade?
    private var storedBlur: Keyframed<Double>?
    private var storedOpacity: Keyframed<Double>?

    private enum CodingKeys: String, CodingKey {
        case width, height, position, rotation, corners, keepsAspectRatio, chromaKey, mask
        case storedBlur = "blur"
        case storedOpacity = "opacity"
        case storedPerspective = "perspective"
        case storedGrade = "color"
    }

    package var grade: ColorGrade {
        get { storedGrade ?? ColorGrade() }
        set { storedGrade = newValue == ColorGrade() ? nil : newValue }
    }

    package mutating func resetGeometry() {
        width = Keyframed(100)
        height = Keyframed(100)
        keepsAspectRatio = true
        position = Keyframed(PicturePosition())
        rotation = Keyframed(0)
        corners = Keyframed(PictureCorners())
    }

    public var blur: Keyframed<Double> {
        get { storedBlur ?? Keyframed(0) }
        set { storedBlur = newValue == Keyframed(0) ? nil : newValue }
    }

    public var opacity: Keyframed<Double> {
        get { storedOpacity ?? Keyframed(100) }
        set { storedOpacity = newValue == Keyframed(100) ? nil : newValue }
    }

    // A custom Bézier curve can overshoot either endpoint.
    package func opacityPercent(at time: Int64) -> Double {
        min(100, max(0, storedOpacity?.value(at: time) ?? 100))
    }

    var changesOpacity: Bool { storedOpacity?.differs(from: 100) == true }

    public init() {}

    public var affectsPicture: Bool {
        width.differs(from: 100) || height.differs(from: 100) || position.differs(from: PicturePosition())
            || rotation.differs(from: 0) || corners.differs(from: PictureCorners()) || chromaKey?.enabled == true
            || storedPerspective?.affectsPicture == true || mask != nil || storedGrade?.affectsPicture == true || storedBlur?.differs(from: 0) == true
            || changesOpacity
    }

    func gradedImage(_ source: CIImage, at time: Int64, frame: Int64) -> CIImage {
        storedGrade?.apply(to: source, at: time, frame: frame) ?? source
    }

    public func segments(for channel: PictureChannel) -> [KeyframeSegment] {
        switch channel {
        case .width: return width.segments
        case .height: return height.segments
        case .position: return position.segments
        case .rotation: return rotation.segments
        case .corners: return corners.segments
        case .blur: return blur.segments
        case .opacity: return opacity.segments
        case .tilt(let p): return perspective[p].segments
        case .pin(let p): return perspective[p].segments
        case .grade(let p): return grade[p].segments
        }
    }

    public var linkedScaleKeyTimes: [Int64] {
        Set(keyTimes(for: .width) + keyTimes(for: .height)).sorted()
    }

    public func linkedScaleSegment(from start: Int64, to end: Int64) -> KeyframeSegment {
        // The unified scale reads the width curve, or the height curve if only height moves in this interval.
        var reference = width.value(at: start) == width.value(at: end) ? height : width
        reference.setKey(at: start, enabled: true)
        reference.setKey(at: end, enabled: true)
        return KeyframeSegment(start: start, end: end, curve: reference.keys.first { $0.time == start }?.outgoing)
    }

    public mutating func setLinkedScaleCurve(_ curve: KeyframeCurve, on segment: KeyframeSegment) {
        let times = linkedScaleKeyTimes
        guard keepsAspectRatio, let index = times.firstIndex(of: segment.start),
              index + 1 < times.count, times[index + 1] == segment.end else { return }
        // Old drafts can have separate keyframe times. Insert only the edited interval's missing endpoints.
        for time in [segment.start, segment.end] {
            width.setKey(at: time, enabled: true)
            height.setKey(at: time, enabled: true)
        }
        width.setCurve(curve, from: segment.start, to: segment.end)
        height.setCurve(curve, from: segment.start, to: segment.end)
    }

    public mutating func setCurve(_ curve: KeyframeCurve, for channel: PictureChannel, on segment: KeyframeSegment) {
        let start = segment.start
        let end = segment.end
        switch channel {
        case .width, .height:
            if channel == .width || keepsAspectRatio { width.setCurve(curve, from: start, to: end) }
            if channel == .height || keepsAspectRatio { height.setCurve(curve, from: start, to: end) }
        case .position: position.setCurve(curve, from: start, to: end)
        case .rotation: rotation.setCurve(curve, from: start, to: end)
        case .corners: corners.setCurve(curve, from: start, to: end)
        case .blur: blur.setCurve(curve, from: start, to: end)
        case .opacity: opacity.setCurve(curve, from: start, to: end)
        case .tilt(let p): perspective[p].setCurve(curve, from: start, to: end)
        case .pin(let p): perspective[p].setCurve(curve, from: start, to: end)
        case .grade(let p): grade[p].setCurve(curve, from: start, to: end)
        }
    }

    public func keyTimes(for channel: PictureChannel) -> [Int64] {
        switch channel {
        case .width: return width.keys.map(\.time)
        case .height: return height.keys.map(\.time)
        case .position: return position.keys.map(\.time)
        case .rotation: return rotation.keys.map(\.time)
        case .corners: return corners.keys.map(\.time)
        case .blur: return blur.keys.map(\.time)
        case .opacity: return opacity.keys.map(\.time)
        case .tilt(let p): return perspective[p].keys.map(\.time)
        case .pin(let p): return perspective[p].keys.map(\.time)
        case .grade(let p): return grade[p].keys.map(\.time)
        }
    }

    public mutating func toggleKeys(for channels: [PictureChannel], at time: Int64) {
        let enable = !channels.allSatisfy { keyTimes(for: $0).contains(time) }
        for channel in channels {
            switch channel {
            case .width: width.setKey(at: time, enabled: enable)
            case .height: height.setKey(at: time, enabled: enable)
            case .position: position.setKey(at: time, enabled: enable)
            case .rotation: rotation.setKey(at: time, enabled: enable)
            case .corners: corners.setKey(at: time, enabled: enable)
            case .blur: blur.setKey(at: time, enabled: enable)
            case .opacity: opacity.setKey(at: time, enabled: enable)
            case .tilt(let p): perspective[p].setKey(at: time, enabled: enable)
            case .pin(let p): perspective[p].setKey(at: time, enabled: enable)
            case .grade(let p): grade[p].setKey(at: time, enabled: enable)
            }
        }
    }

    public mutating func scale(width editingWidth: Bool, to target: Double, at time: Int64) {
        let property = editingWidth ? \Self.width : \Self.height
        let other = editingWidth ? \Self.height : \Self.width
        let range = Self.scaleRange
        let target = min(range.upperBound, max(range.lowerBound, target))
        guard keepsAspectRatio else {
            self[keyPath: property].edit(target, at: time)
            return
        }
        let current = self[keyPath: property].value(at: time)
        let companion = self[keyPath: other].value(at: time)
        let factor = min(range.upperBound / max(current, companion),
                         max(range.lowerBound / min(current, companion), target / current))
        let animated = !width.keys.isEmpty || !height.keys.isEmpty
        if animated {
            for time in linkedScaleKeyTimes {
                width.setKey(at: time, enabled: true)
                height.setKey(at: time, enabled: true)
            }
            self[keyPath: property].setKey(at: time, enabled: true)
            self[keyPath: other].setKey(at: time, enabled: true)
        }
        self[keyPath: property].edit(current * factor, at: time)
        self[keyPath: other].edit(companion * factor, at: time)
    }

    public func sample(at time: Int64) -> PictureValues {
        PictureValues(width: width.value(at: time), height: height.value(at: time), position: position.value(at: time),
                      rotation: rotation.value(at: time), corners: corners.value(at: time),
                      blur: blur.value(at: time), opacity: opacityPercent(at: time))
    }

    func split(at time: Int64) -> (Self, Self) {
        var left = self
        var right = self
        (left.width, right.width) = width.split(at: time)
        (left.height, right.height) = height.split(at: time)
        (left.position, right.position) = position.split(at: time)
        (left.rotation, right.rotation) = rotation.split(at: time)
        (left.corners, right.corners) = corners.split(at: time)
        (left.blur, right.blur) = blur.split(at: time)
        if let storedOpacity { (left.opacity, right.opacity) = storedOpacity.split(at: time) }
        if let storedPerspective { (left.perspective, right.perspective) = storedPerspective.split(at: time) }
        if let storedGrade { (left.grade, right.grade) = storedGrade.split(at: time) }
        return (left, right)
    }

    mutating func alignKeys(position clipStart: Int64, duration: Int64, grid: FrameGrid) {
        let first = grid.atOrAfter(clipStart)
        let last = grid.lastFrame(of: clipStart + duration)
        guard first <= last else { return }
        func aligned(_ time: Int64) -> Int64 {
            // A trim can hide keys outside the visible source range until the clip is extended again.
            if time < 0 || time >= duration { return time }
            return min(last, max(first, grid.nearest(to: clipStart + time))) - clipStart
        }
        remapKeys(aligned)
    }

    mutating func shiftKeys(by offset: Int64) { remapKeys { $0 + offset } }

    private mutating func remapKeys(_ map: (Int64) -> Int64) {
        width.remapKeys(map)
        height.remapKeys(map)
        position.remapKeys(map)
        rotation.remapKeys(map)
        corners.remapKeys(map)
        blur.remapKeys(map)
        storedOpacity?.remapKeys(map)
        storedPerspective?.remapKeys(map)
        storedGrade?.remapKeys(map)
    }
}

public struct PictureValues {
    public let width: Double
    public let height: Double
    public let position: PicturePosition
    public let rotation: Double
    public let corners: PictureCorners
    public let blur: Double
    public let opacity: Double

    private func fittedSize(_ source: CGSize, in canvas: CGSize) -> CGSize {
        let factor = min(canvas.width / source.width, canvas.height / source.height)
        return CGSize(width: source.width * factor * width / 100, height: source.height * factor * height / 100)
    }

    public func bounds(source: CGSize, canvas: CGSize) -> CGRect {
        CGRect(x: 0, y: 0, width: 1, height: 1).applying(previewTransform(source: source, canvas: canvas))
    }

    package func size(source: CGSize, canvas: CGSize) -> CGSize { fittedSize(source, in: canvas) }

    /// Maps normalized source coordinates to the preview canvas, both with top-left origins.
    package func previewTransform(source: CGSize, canvas: CGSize) -> CGAffineTransform {
        let size = fittedSize(source, in: canvas)
        return CGAffineTransform(translationX: -0.5, y: -0.5)
            .concatenating(CGAffineTransform(scaleX: size.width, y: size.height))
            .concatenating(CGAffineTransform(rotationAngle: rotation * .pi / 180))
            .concatenating(CGAffineTransform(translationX: canvas.width / 2 + position.x, y: canvas.height / 2 + position.y))
    }
}

public enum PictureAlignment: CaseIterable {
    case left, center, right, top, middle, bottom

    public func position(for values: PictureValues, source: CGSize, canvas: CGSize) -> PicturePosition {
        let bounds = values.bounds(source: source, canvas: canvas)
        var position = values.position
        switch self {
        case .left: position.x -= bounds.minX
        case .center: position.x = 0
        case .right: position.x += canvas.width - bounds.maxX
        case .top: position.y -= bounds.minY
        case .middle: position.y = 0
        case .bottom: position.y += canvas.height - bounds.maxY
        }
        return position
    }
}

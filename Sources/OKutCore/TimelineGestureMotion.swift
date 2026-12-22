import Foundation

package protocol TimelineGestureValue {
    func interpolated(toward target: Self, fraction: Double) -> Self
}

extension CGPoint: TimelineGestureValue {
    package func interpolated(toward target: CGPoint, fraction: Double) -> CGPoint {
        CGPoint(x: x + (target.x - x) * fraction, y: y + (target.y - y) * fraction)
    }
}

/// Coalesce dense input at display refresh. Bridge irregular samples toward their known target
/// without predicting past it. A new sample starts from the last value actually displayed.
package struct TimelineGestureMotion<Value: TimelineGestureValue> {
    package private(set) var target: Value
    private var displayed: Value
    private var from: Value
    private var previousTimestamp: Double?
    private var start = 0.0
    private var duration = 0.0
    private var recentGap = 0.0
    package private(set) var pending = false

    package init(_ value: Value) {
        target = value
        displayed = value
        from = value
    }

    package mutating func receive(_ value: Value, timestamp: Double, now: Double, framePeriod: Double, largeFirstStep: Bool = false) {
        let first = previousTimestamp == nil
        let gap = previousTimestamp.map { timestamp - $0 } ?? 0
        previousTimestamp = timestamp
        target = value
        from = displayed
        start = now - framePeriod * 0.5
        if first && largeFirstStep {
            // An unusually large first packet also occurs at the finger-to-momentum handoff.
            // Dense subsequent input supersedes this ramp immediately.
            recentGap = 0.067
            duration = 0.105
        } else if gap > max(0.011, framePeriod * 1.4) {
            recentGap = max(gap, recentGap * 0.85)
            duration = min(0.142, recentGap * 1.8)
        } else {
            recentGap = 0
            duration = 0
        }
        pending = true
    }

    package mutating func sample(at now: Double, finish: Bool = false) -> Value? {
        guard pending else { return nil }
        let t = finish || duration == 0 ? 1 : min(1, max(0, (now - start) / duration))
        if t == 1 {
            displayed = target
            pending = false
        } else {
            displayed = from.interpolated(toward: target, fraction: 1 - pow(1 - t, 3))
        }
        return displayed
    }
}

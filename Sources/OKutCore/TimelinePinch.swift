import Foundation

/// Input is incremental. Clamp each sample so reversing direction at a limit responds immediately.
package struct TimelinePinch: TimelineGestureValue {
    /// Leave one point for native scroll view rounding when fitting the document.
    package static let fitMargin = 1.0
    package private(set) var zoom: Double
    package private(set) var origin: Double
    private let range: ClosedRange<Double>
    private var intendedOrigin: Double
    private let anchor: Double
    private let viewport: Double
    private let durationWidth: Double
    private let tail: Double

    package init(zoom: Double, origin: Double, range: ClosedRange<Double>, anchor: Double,
                 viewport: Double, durationWidth: Double, tail: Double) {
        self.zoom = zoom
        self.origin = origin
        intendedOrigin = origin
        self.range = range
        self.anchor = min(viewport, max(0, anchor))
        self.viewport = viewport
        self.durationWidth = durationWidth
        self.tail = tail
    }

    package func interpolated(toward target: Self, fraction: Double) -> Self {
        var result = self
        let scale = zoom * pow(target.zoom / zoom, fraction)
        // The anchor's document coordinate is linear with scale, including at a clamped edge.
        let progress = target.zoom == zoom ? fraction : (scale - zoom) / (target.zoom - zoom)
        result.zoom = scale
        result.origin = origin + (target.origin - origin) * progress
        result.intendedOrigin = intendedOrigin + (target.intendedOrigin - intendedOrigin) * progress
        return result
    }

    package mutating func ingest(_ delta: Double) {
        guard delta.isFinite, delta > -1 else { return }
        let scale = min(range.upperBound, max(range.lowerBound, zoom * (1 + delta)))
        guard scale != zoom else { return }
        let anchored = (intendedOrigin + anchor) * (scale / zoom) - anchor
        let overflow = durationWidth * scale + tail - viewport
        origin = min(max(0, overflow), max(0, anchored))
        intendedOrigin = anchored
        if scale < zoom {
            // Rebase at a real edge, retaining the subpoint of anchor motion hidden
            // by the fit margin. Discarding it on reversal magnifies the error later.
            let fitSlack = min(Self.fitMargin, max(0, viewport - (durationWidth * range.lowerBound + tail)))
            if anchored < 0 || anchored > origin + fitSlack {
                intendedOrigin = origin
            }
        }
        zoom = scale
    }
}

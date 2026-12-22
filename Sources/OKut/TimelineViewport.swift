import AppKit
import Observation
import SwiftUI

/// Native scrolling reuses buffered media. Pinching draws at the current anchored origin.
@Observable final class TimelineViewport {
    private(set) var x = 0.0
    private(set) var y = 0.0
    var pinchZoom: Double?
    private var bufferedX = 0.0
    private var bufferedY = 0.0
    @ObservationIgnored weak var scrollView: NSScrollView?

    var point: CGPoint { CGPoint(x: x, y: y) }

    func move(to origin: CGPoint) {
        moveX(to: origin.x)
        moveY(to: origin.y)
    }

    func moveY(to value: Double) {
        guard value != y else { return }
        y = value
        if abs(value - bufferedY) >= 48 { bufferedY = floor(value) }
    }

    func verticalDrawingRange(height: Double) -> ClosedRange<Double> {
        // Magnification locks vertical scrolling. Offscreen rows need no new layout at each scale.
        if pinchZoom != nil { return max(0, floor(y))...ceil(y + height) }
        return max(0, bufferedY - 64)...(bufferedY + height + 64)
    }

    func moveX(to value: Double) {
        guard value != x else { return }
        x = value
        if abs(value - bufferedX) >= 320 { bufferedX = floor(value) }
    }

    func drawingRange(viewport: Double, content: Double) -> ClosedRange<Double> {
        // Pinching already redraws each frame at a new scale and anchored origin.
        // Only native scrolling needs the extra offscreen strips between buffer updates.
        if pinchZoom != nil {
            let left = min(max(0, floor(x)), max(0, content - viewport))
            return left...min(content, ceil(left + viewport) + 1)
        }
        let anchor = min(bufferedX, max(0, content - viewport))
        return max(0, anchor - 480)...min(content, anchor + viewport + 480)
    }
}

/// The pinned headers pan the same clip view as the tracks. Its bounds update synchronously,
/// so two wheel packets arriving during one display frame cannot lose each other's displacement.
struct TimelineScrollCapture: NSViewRepresentable {
    let position: TimelineViewport
    func makeNSView(context: Context) -> Capture { Capture(position: position) }
    func updateNSView(_ view: Capture, context: Context) { view.capture() }

    final class Capture: NSView {
        private let position: TimelineViewport
        init(position: TimelineViewport) {
            self.position = position
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); capture() }
        func capture() {
            if let scroll = enclosingScrollView { position.scrollView = scroll }
        }
    }
}

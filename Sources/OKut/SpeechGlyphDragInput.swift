import AppKit
import OKutCore
import SwiftUI

struct SpeechGlyphFrames: PreferenceKey {
    static var defaultValue: [Int: CGRect] { [:] }
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

// Listen at the scroll content so a drag can leave its starting row as lazy rows scroll on/off screen.
// Native buttons still handle keyboard/VoiceOver activation and clicks outside the glyphs.
struct SpeechGlyphDragInput: NSViewRepresentable {
    let frames: [Int: CGRect]
    let enabled: Bool
    let begin: (Int, Bool) -> SpeechGlyphRangeSelection?
    let update: (Set<Int>) -> Void

    func makeNSView(context: Context) -> InputView { InputView() }

    func updateNSView(_ view: InputView, context: Context) {
        view.frames = frames
        view.begin = enabled ? begin : nil
        view.update = update
        if !enabled { view.endDrag() }
    }

    static func dismantleNSView(_ view: InputView, coordinator: ()) { view.stop() }

    final class InputView: NSView {
        var frames: [Int: CGRect] = [:]
        var begin: ((Int, Bool) -> SpeechGlyphRangeSelection?)?
        var update: ((Set<Int>) -> Void)?
        private var monitor: Any?
        private var range: SpeechGlyphRangeSelection?
        private var lastID: Int?
        private var pointer = NSPoint.zero
        private var scrolling: Timer?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) {
                [weak self] event in
                let handled = MainActor.assumeIsolated { self?.consume(event) == true }
                return handled ? nil : event
            }
        }

        func stop() {
            endDrag()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        func endDrag() {
            range = nil
            lastID = nil
            scrolling?.invalidate()
            scrolling = nil
        }

        private func consume(_ event: NSEvent) -> Bool {
            guard let window, event.window === window else {
                if event.type == .leftMouseUp { endDrag() }
                return false
            }
            pointer = event.locationInWindow
            let point = convert(pointer, from: nil)
            switch event.type {
            case .leftMouseDown:
                endDrag()
                guard visibleRect.contains(point), let id = glyph(at: point),
                      let range = begin?(id, event.modifierFlags.contains(.shift)) else { return false }
                self.range = range
                select(id)
            case .leftMouseDragged:
                guard range != nil else { return false }
                followPointer()
                if scrolling == nil {
                    let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
                        MainActor.assumeIsolated { self?.scrollAtEdge() }
                    }
                    RunLoop.main.add(timer, forMode: .common)
                    scrolling = timer
                }
            case .leftMouseUp:
                guard range != nil else { return false }
                followPointer()
                endDrag()
            default: return false
            }
            return true
        }

        private func glyph(at point: CGPoint) -> Int? {
            frames.first { $0.value.contains(point) }?.key
        }

        private func select(_ id: Int) {
            guard lastID != id, let range else { return }
            lastID = id
            update?(range.through(id))
        }

        private func followPointer() {
            let point = convert(pointer, from: nil)
            let visible = visibleRect
            guard !visible.isEmpty else { return }
            let clipped = CGPoint(x: min(max(point.x, visible.minX), visible.maxX - 1),
                                  y: min(max(point.y, visible.minY), visible.maxY - 1))
            if let id = glyph(at: clipped) {
                select(id)
            } else if let nearest = frames.filter({ $0.value.minY <= clipped.y && clipped.y < $0.value.maxY })
                .min(by: { abs($0.value.midX - clipped.x) < abs($1.value.midX - clipped.x) }) {
                select(nearest.key)
            }
        }

        private func scrollAtEdge() {
            guard NSEvent.pressedMouseButtons & 1 != 0 else { endDrag(); return }
            guard let scroll = enclosingScrollView, let document = scroll.documentView else { return }
            let content = scroll.contentView
            let point = convert(pointer, from: nil)
            let visible = visibleRect
            let edge: CGFloat = 24
            let distance: CGFloat
            if point.y < visible.minY + edge { distance = point.y - visible.minY - edge }
            else if point.y > visible.maxY - edge { distance = point.y - visible.maxY + edge }
            else { return }
            let step = min(18, max(-18, distance * 0.6)) * (document.isFlipped ? 1 : -1)
            var target = content.bounds
            target.origin.y += step
            let origin = content.constrainBoundsRect(target).origin
            if origin != content.bounds.origin {
                content.scroll(to: origin)
                scroll.reflectScrolledClipView(content)
            }
            followPointer()
        }
    }
}

import AppKit
import OKutCore
import QuartzCore
import SwiftUI

struct TimelineTrackpadInput: NSViewRepresentable {
    let beginPinch: (CGPoint) -> TimelinePinch?
    let applyPinch: (TimelinePinch) -> Void
    let endPinch: () -> Void
    struct PanBounds {
        let origin: CGPoint
        let maximum: CGPoint
    }
    let beginPan: () -> PanBounds?
    let applyPan: (CGPoint) -> Void
    let endPan: () -> Void
    let panHeader: (CGVector) -> Void
    let trimCursor: (CGPoint) -> NSCursor?
    let pickFrame: (Double) -> Bool

    let clipMenu: (CGPoint) -> NSMenu?

    func makeNSView(context: Context) -> MonitorView { MonitorView() }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.beginPinch = beginPinch
        view.applyPinch = applyPinch
        view.endPinch = endPinch
        #if ZOOM_QA
        ZoomProbe.shared.attach(view)
        #endif
        view.beginPan = beginPan
        view.applyPan = applyPan
        view.endPan = endPan
        view.panHeader = panHeader
        view.clipMenu = clipMenu
        view.trimCursor = trimCursor
        view.pickFrame = pickFrame
    }

    final class MonitorView: NSView {
        var beginPinch: ((CGPoint) -> TimelinePinch?)?
        var applyPinch: ((TimelinePinch) -> Void)?
        var endPinch: (() -> Void)?
        private var diagnostics: GestureDiagnostics?
        private var pinch: TimelineGestureMotion<TimelinePinch>?
        private var pan: TimelineGestureMotion<CGPoint>?
        private var panMaximum = CGPoint.zero
        var beginPan: (() -> PanBounds?)?
        var applyPan: ((CGPoint) -> Void)?
        var endPan: (() -> Void)?
        private var link: CADisplayLink?
        private var framePeriod = 1.0 / 60
        private var releasePending = false
        private var deadline = 0.0
        private var lastInput = 0.0

        var panHeader: ((CGVector) -> Void)?
        var trimCursor: ((CGPoint) -> NSCursor?)?
        var pickFrame: ((Double) -> Bool)?
        private var finishingFrameClick = false
        var clipMenu: ((CGPoint) -> NSMenu?)?
        private var monitor: Any?
        private var previousMouseMovedSetting: Bool?
        private var activeCursor: NSCursor?
        override var isFlipped: Bool { true }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if let newWindow, newWindow === window, monitor != nil { return }
            finishMotion()
            finishingFrameClick = false
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            if let previousMouseMovedSetting { window?.acceptsMouseMovedEvents = previousMouseMovedSetting }
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
            clearTrimCursor()
            guard let newWindow else { return }
            previousMouseMovedSetting = newWindow.acceptsMouseMovedEvents
            newWindow.acceptsMouseMovedEvents = true
            NotificationCenter.default.addObserver(self, selector: #selector(windowDidResignKey(_:)),
                                                   name: NSWindow.didResignKeyNotification, object: newWindow)
            var monitored: NSEvent.EventTypeMask = [
                .magnify, .scrollWheel, .mouseMoved, .mouseExited, .cursorUpdate,
                .leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown, .keyDown
            ]
            #if ZOOM_QA
            if PinchReplay.enabled { monitored.insert(.applicationDefined) }
            #endif
            monitor = NSEvent.addLocalMonitorForEvents(matching: monitored) { [weak self] event in
                let consumed = MainActor.assumeIsolated { self?.handle(event) == true }
                return consumed ? nil : event
            }
        }

        private func handle(_ event: NSEvent) -> Bool {
            let type: NSEvent.EventType
            #if ZOOM_QA
            let replay = event.type == .applicationDefined && event.subtype.rawValue == 2107 && PinchReplay.enabled
            if replay { PinchReplay.shared.receive(event) }
            type = replay ? .magnify : event.type
            #else
            type = event.type
            #endif
            guard let window, event.window === window, window.attachedSheet == nil else {
                clearTrimCursor()
                return false
            }
            let point = convert(event.locationInWindow, from: nil)
            let inside = bounds.contains(point)
            if finishingFrameClick, type == .leftMouseDragged || type == .leftMouseUp {
                if type == .leftMouseUp { finishingFrameClick = false }
                return true
            }
            if type == .keyDown || type == .leftMouseDown || type == .rightMouseDown {
                finishMotion()
                if type == .keyDown { return false }
            }
            if type == .leftMouseDown {
                finishingFrameClick = inside && point.x >= TimelineLayout.headWidth
                    && pickFrame?(point.x - TimelineLayout.headWidth) == true
                if finishingFrameClick { return true }
            }
            if inside, type == .rightMouseDown || (type == .leftMouseDown && event.modifierFlags.contains(.control)),
               let menu = clipMenu?(point) {
                NSMenu.popUpContextMenu(menu, with: event, for: self)
                return true
            }
            if inside, type == .leftMouseDown, window.firstResponder is NSTextView {
                window.makeFirstResponder(nil)
            }
            if type != .magnify && type != .scrollWheel {
                guard inside, let cursor = trimCursor?(point) else {
                    clearTrimCursor()
                    return false
                }
                if activeCursor !== cursor || NSCursor.current !== cursor { cursor.set() }
                activeCursor = cursor
                // Keep AppKit and SwiftUI from overwriting the cursor during a trim hover.
                return type == .mouseMoved || type == .cursorUpdate
            }

            if type == .magnify {
                #if ZOOM_QA
                let delta = replay ? Double(bitPattern: UInt64(bitPattern: Int64(event.data2))) : event.magnification
                let phase = replay ? NSEvent.Phase(rawValue: UInt(event.data1)) : event.phase
                #else
                let delta = event.magnification
                let phase = event.phase
                #endif
                if pan != nil || (phase.contains(.began) && pinch != nil) { finishMotion() }
                if pinch == nil {
                    guard inside, !phase.contains(.ended), !phase.contains(.cancelled),
                          !phase.contains(.mayBegin), let initial = beginPinch?(point) else { return false }
                    #if ZOOM_QA
                    if replay { PinchReplay.shared.pinchStarts += 1 }
                    #endif
                    pinch = TimelineGestureMotion(initial)
                    if GestureDiagnostics.enabled { diagnostics = GestureDiagnostics(.pinch) }
                    startClock()
                }
                diagnostics?.input(event.timestamp)
                let now = CACurrentMediaTime()
                if !phase.contains(.cancelled), delta != 0, var target = pinch?.target {
                    target.ingest(delta)
                    pinch?.receive(target, timestamp: event.timestamp, now: now, framePeriod: framePeriod,
                                   largeFirstStep: abs(delta) > 0.025)
                }
                markInput(ending: phase.contains(.ended) || phase.contains(.cancelled), now: now)
                if !phase.isEmpty && !releasePending { deadline = .infinity }
                #if ZOOM_QA
                if replay, phase.contains(.ended), let origin = pinch?.target.origin {
                    PinchReplay.shared.checkImmediatePan(on: self, from: origin)
                }
                #endif
                return true
            }
            if !inside && (pan == nil || event.phase.contains(.began)) {
                if pan != nil { finishMotion() }
                return false
            }
            // The pinned ruler and track labels sit outside the native scroll view.
            return routeWheel(event, header: point.y < TimelineLayout.rulerHeight || point.x < TimelineLayout.headWidth)
        }

        func routeWheel(_ event: NSEvent, header: Bool) -> Bool {
            if pinch != nil {
                // New fingers can start a pan even if AppKit omitted the terminal magnification event.
                if releasePending || (event.phase.contains(.began) && event.momentumPhase.isEmpty) {
                    finishMotion()
                } else {
                    return true
                }
            }

            let scale = event.hasPreciseScrollingDeltas ? 1.0 : 10.0
            var dx = event.scrollingDeltaX * scale
            var dy = event.scrollingDeltaY * scale
            if dx == 0, event.modifierFlags.contains(.shift) { dx = dy; dy = 0 }
            let delta = CGVector(dx: dx, dy: dy)
            if !event.hasPreciseScrollingDeltas {
                if pan != nil { finishMotion() }
                if header { panHeader?(delta) }
                return header
            }

            let phase = event.phase
            let momentum = event.momentumPhase
            if phase.contains(.began), pan != nil { finishMotion() }
            if pan == nil {
                guard dx != 0 || dy != 0,
                      let bounds = beginPan?() else {
                    if header { panHeader?(delta) }
                    return header
                }
                pan = TimelineGestureMotion(bounds.origin)
                panMaximum = bounds.maximum
                if GestureDiagnostics.enabled { diagnostics = GestureDiagnostics(.pan) }
                startClock()
            }
            diagnostics?.input(event.timestamp)
            let now = CACurrentMediaTime()
            if let old = pan?.target, dx != 0 || dy != 0 {
                // Clamp each packet, not their sum. A reversal at an edge must respond immediately.
                let target = CGPoint(x: min(panMaximum.x, max(0, old.x - dx)),
                                     y: min(panMaximum.y, max(0, old.y - dy)))
                if old != target {
                    pan?.receive(target, timestamp: event.timestamp, now: now, framePeriod: framePeriod,
                                 largeFirstStep: max(abs(dx), abs(dy)) > 18)
                }
            }
            let ending = momentum.contains(.ended) || momentum.contains(.cancelled) ||
                         (momentum.isEmpty && (phase.contains(.ended) || phase.contains(.cancelled)))
            markInput(ending: ending, now: now)
            return true
        }

        private func markInput(ending: Bool, now: Double) {
            releasePending = ending
            lastInput = now
            if link?.isPaused == true { link?.isPaused = false }
            deadline = now + (ending ? 0.032 : 0.32)
        }

        private func startClock() {
            guard link == nil else { return }
            let rate = Float(max(1, window?.screen?.maximumFramesPerSecond ?? 60))
            framePeriod = 1 / Double(rate)
            let clock = displayLink(target: self, selector: #selector(refreshMotion))
            clock.preferredFrameRateRange = .init(minimum: min(60, rate), maximum: rate, preferred: rate)
            clock.add(to: .main, forMode: .common)
            link = clock
        }

        @objc private func refreshMotion() {
            let now = CACurrentMediaTime()
            diagnostics?.displayRefresh(at: now)
            if now >= deadline { finishMotion(); return }
            if let value = pinch?.sample(at: now) {
                applyPinch?(value)
                diagnostics?.frame()
            }
            if let value = pan?.sample(at: now) {
                applyPan?(value)
                diagnostics?.frame()
            }
            if pinch?.pending != true && pan?.pending != true {
                if releasePending { finishMotion() }
                else if deadline == .infinity && now - lastInput > 0.2 { link?.isPaused = true }
            }
        }

        private func finishMotion() {
            guard pinch != nil || pan != nil else { return }
            link?.invalidate()
            link = nil
            let now = CACurrentMediaTime()
            if pinch != nil {
                if let value = pinch?.sample(at: now, finish: true) {
                    applyPinch?(value)
                    diagnostics?.frame()
                }
                pinch = nil
                endPinch?()
            }
            if pan != nil {
                if let value = pan?.sample(at: now, finish: true) {
                    applyPan?(value)
                    diagnostics?.frame()
                }
                pan = nil
                endPan?()
            }
            diagnostics?.finish(screenHz: window?.screen?.maximumFramesPerSecond ?? 0)
            diagnostics = nil
            releasePending = false
        }

        @objc private func windowDidResignKey(_: Notification) {
            finishMotion()
            clearTrimCursor()
        }

        private func clearTrimCursor() {
            if let activeCursor, NSCursor.current === activeCursor { NSCursor.arrow.set() }
            activeCursor = nil
        }
    }
}

final class TimelineMenuAction: NSMenuItem {
    private let performAction: () -> Void
    init(_ title: String, action: @escaping () -> Void) {
        performAction = action
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError("Not instantiated from a storyboard") }
    @objc private func invoke() { performAction() }
}

#if ZOOM_QA
import AppKit
import QuartzCore

/// Test-only driver. Run the same native window and magnification handler on both builds.
@MainActor final class ZoomProbe: NSObject {
    static let shared = ZoomProbe()
    static var output: String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--zoom-report"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }
    private weak var view: TimelineTrackpadInput.MonitorView?
    private var link: CADisplayLink?
    private var last: CFTimeInterval?
    private var lastZoom = 1.0
    private var intervals: [Double] = []
    private var calls: [Double] = []
    private var actual: [Double] = []
    private var index = 0
    private var started = false
    var clipCount: (() -> Int)?
    var play: (() -> Void)?
    var playing: (() -> Bool)?
    var playhead: (() -> Int64)?
    private var playingFrames = 0
    var readZoom: (() -> Double)?
    var writeSlider: ((Double) -> Void)?
    var minZoom: (() -> Double)?
    var isPinching: (() -> Bool)?
    var checkRuler: ((Double, Double) -> Int64)?
    var physicalX: (() -> Double)?
    var actualOffset: (() -> Double)?
    var verticalOffset: (() -> Double)?
    var clipAtPoint: ((CGPoint) -> UUID?)?
    var selectedClip: (() -> UUID?)?

    func showAudioLanes() {
        guard CommandLine.arguments.contains("--audio-lanes"),
              let scroll = PinchReplay.shared.marker?.enclosingScrollView,
              let document = scroll.documentView else { return }
        let clip = scroll.contentView
        var bounds = clip.bounds
        bounds.origin.y = max(0, document.frame.height - bounds.height)
        clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
        scroll.reflectScrolledClipView(clip)
    }

    func finishReplay(_ report: [String: Any], on view: TimelineTrackpadInput.MonitorView) {
        func finish(hit: Bool?) {
            var result = report
            if let hit {
                result["clipHit"] = hit
                result["keyWindow"] = view.window?.isKeyWindow == true
            }
            if let path = Self.output, let data = try? JSONSerialization.data(withJSONObject: result) {
                try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
            }
            NSApp.terminate(nil)
        }
        guard CommandLine.arguments.contains("--check-target") else { finish(hit: nil); return }
        guard let window = view.window else { finish(hit: false); return }
        let x = TimelineLayout.headWidth + (view.bounds.width - TimelineLayout.headWidth) * 0.43
        for y in stride(from: TimelineLayout.rulerHeight + 12, to: view.bounds.height - 4, by: 8) {
            let local = CGPoint(x: x, y: y)
            guard let id = clipAtPoint?(local), clipAtPoint?(CGPoint(x: x + 2, y: y)) == id else { continue }
            // End a one-point pan and press immediately while the navigation surface is still active.
            for phase in [CGScrollPhase.began, .ended] {
                guard let packet = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                    wheel1: 0, wheel2: phase == .began ? -1 : 0, wheel3: 0) else { finish(hit: false); return }
                packet.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                packet.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
                if let event = NSEvent(cgEvent: packet) { _ = view.routeWheel(event, header: false) }
            }
            let whereInWindow = view.convert(local, to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: whereInWindow, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) else {
                    finish(hit: false)
                    return
                }
                NSApp.postEvent(event, atStart: false)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                let selected = self.selectedClip?()
                if selected != id { fputs("hit mismatch: key=\(window.isKeyWindow), expected=\(id), selected=\(String(describing: selected))\n", stderr) }
                finish(hit: selected == id)
            }
            return
        }
        finish(hit: false)
    }

    private var offsetSamples: [Double] = []
    private let legs = 4
    private let steps = 32
    func attach(_ view: TimelineTrackpadInput.MonitorView) {
        guard !started, Self.output != nil else { return }
        if PinchReplay.enabled { fputs("attached\n", stderr) }
        started = true
        self.view = view
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in self?.start() }
    }
    private func start() {
        guard let view, let window = view.window, let screen = window.screen else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.start() }
            return
        }
        window.makeKeyAndOrderFront(nil)
        if CommandLine.arguments.contains("--pan-replay") { PanReplay.shared.start(on: view); return }
        if PinchReplay.enabled { PinchReplay.shared.start(on: view); return }
        if CommandLine.arguments.contains("--playing") { play?() }
        let link = view.displayLink(target: self, selector: #selector(tick(_:)))
        let rate = Float(screen.maximumFramesPerSecond)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, rate), maximum: rate, preferred: rate)
        self.link = link
        link.add(to: .main, forMode: .common)
    }
    @objc private func tick(_ display: CADisplayLink) {
        guard let view, let window = view.window else { return }
        let now = CACurrentMediaTime()
        if let last {
            if playing?() == true { playingFrames += 1 }
            intervals.append((now - last) * 1000)
            actual.append(readZoom?() ?? -1)
            offsetSamples.append(actualOffset?() ?? -1)
        }
        last = now
        if index == steps * legs {
            display.invalidate()
            let report: [String: Any] = ["intervalMS": intervals, "handlerAndLayoutMS": calls, "observedZoom": actual,
                "offset": offsetSamples, "hz": window.screen?.maximumFramesPerSecond ?? 0, "viewWidth": view.bounds.width,
                "captions": clipCount?() ?? -1, "playingFrames": playingFrames, "endPlayhead": playhead?() ?? -1,
                "stepsPerLeg": steps, "path": ["pinch-out", "pinch-in", "slider-out", "slider-in"]]
            if let out = Self.output, let data = try? JSONSerialization.data(withJSONObject: report) {
                try? data.write(to: URL(fileURLWithPath: out), options: .atomic)
            }
            NSApp.terminate(nil)
            return
        }
        let leg = index / steps
        let p = Double(index % steps + 1) / Double(steps)
        let minimum = minZoom?() ?? 0.01
        let target = pow(minimum, leg.isMultiple(of: 2) ? p : 1 - p)
        if leg < 2 {
            if var pinch = view.beginPinch?(CGPoint(x: view.bounds.width * 0.37, y: 55)) {
                pinch.ingest(target / lastZoom - 1)
                view.applyPinch?(pinch)
                view.endPinch?()
            }
        } else {
            writeSlider?(log(target / minimum) / log(TimelineLayout.maximumZoom / minimum))
        }
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
        calls.append((CACurrentMediaTime() - now) * 1000)
        lastZoom = target
        index += 1
    }
}
#endif

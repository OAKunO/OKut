#if ZOOM_QA
import AppKit
import QuartzCore
import SwiftUI
import OKutCore

// Native queue replay, independent of the display clock. The marker lives inside the rendered lanes.
struct ReplayMarker: NSViewRepresentable {
    final class MarkerView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { PinchReplay.shared.marker = self }
        }
    }
    func makeNSView(context: Context) -> MarkerView { MarkerView() }
    func updateNSView(_ nsView: MarkerView, context: Context) {}

}

@MainActor final class PinchReplay: NSObject {
    static let shared = PinchReplay()
    static let enabled = CommandLine.arguments.contains("--pinch-replay") || CommandLine.arguments.contains("--pan-replay")
    static let editorScene = CommandLine.arguments.contains("--editor-scene")
    private var fixtureWindow: NSWindow?
    func openFixtureWindow() {
        guard let path = ProcessInfo.processInfo.environment["OKUT_DRAFT_PATH"] else { return }
        let url = URL(fileURLWithPath: path)
        do {
            let editor = Editor(draft: try DraftStore(url: url).load(), url: url)
            let root = WorkspaceView(editor: editor, previewMode: .editor, changePreviewMode: { _ in })
                .environment(EditorShortcuts()).preferredColorScheme(.light)
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1260, height: 800),
                                  styleMask: [.titled, .resizable, .closable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.contentView = NSHostingView(rootView: root)
            window.title = "OKut 捏合回放"
            window.center()
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            fixtureWindow = window
            fputs("fixture opened\n", stderr)
        } catch { fputs("fixture: \(error)\n", stderr); NSApp.terminate(nil) }
    }
    weak var marker: NSView?
    var markerSecond = 0.0
    var pinchStarts = 0
    private weak var surface: TimelineTrackpadInput.MonitorView?
    private var link: CADisplayLink?
    private var timer: Timer?
    private var start = 0.0
    private var previousSample = 0.0
    private let releaseZoomed = CommandLine.arguments.contains("--release-zoomed")
    private var panTestOrigin: Double?
    private var lastScale = 0.0
    private var lastChange = 0.0
    private var queued = 0
    private var received = 0
    private var previousFactor = 1.0
    private var frameIntervals: [Double] = []
    private var geometryIntervals: [Double] = []
    private var errors: [Double] = []
    private var inputDelays: [Double] = []
    private var appliedScales: [Double] = []
    private let schedule = GestureReplaySchedule()
    private var count: Int { schedule.times.count }
    private let fraction = 0.62
    private var initialScale = 1.0
    private var peakFactor = 1.0
    private var x: Double { TimelineLayout.headWidth + ((surface?.bounds.width ?? 0) - TimelineLayout.headWidth) * fraction }

    func start(on view: TimelineTrackpadInput.MonitorView) {
        surface = view
        fputs("starting replay (surface=\(view.bounds), minimum=\(String(describing: ZoomProbe.shared.minZoom?())))\n", stderr)
        guard let window = view.window, let minimum = ZoomProbe.shared.minZoom?() else { return }
        initialScale = max(minimum, schedule.fast ? 0.026 : 0.06)
        peakFactor = min(TimelineLayout.maximumZoom / initialScale, schedule.fast ? 25 : 9)
        ZoomProbe.shared.showAudioLanes()
        markerSecond = (x - TimelineLayout.headWidth) / (76 * initialScale)
        ZoomProbe.shared.writeSlider?(log(initialScale / minimum) / log(TimelineLayout.maximumZoom / minimum))
        if CommandLine.arguments.contains("--playing") { ZoomProbe.shared.play?() }
        // Attach ahead of the editor's consuming monitor via a hook at its entry instead.
        let link = view.displayLink(target: self, selector: #selector(frame(_:)))
        let rate = Float(window.screen?.maximumFramesPerSecond ?? 60)
        link.preferredFrameRateRange = .init(minimum: min(60, rate), maximum: rate, preferred: rate)
        self.link = link
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            fputs("clock started marker=\(String(describing: self.marker?.window))\n", stderr)
            self.start = CACurrentMediaTime()
            link.add(to: .main, forMode: .common)
            let timer = Timer(timeInterval: 0.002, repeats: true) { _ in
                MainActor.assumeIsolated { self.enqueue() }
            }
            self.timer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    func checkImmediatePan(on view: TimelineTrackpadInput.MonitorView, from origin: Double) {
        guard CommandLine.arguments.contains("--handoff") else { return }
        panTestOrigin = origin
        for phase in [CGScrollPhase.began, .ended] {
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                   wheel1: 0, wheel2: phase == .began ? -90 : 0, wheel3: 0) else { return }
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
            if let wheel = NSEvent(cgEvent: cg) { _ = view.routeWheel(wheel, header: false) }
        }
    }

    func receive(_ event: NSEvent) {
        received += 1
        inputDelays.append((CACurrentMediaTime() - event.timestamp) * 1000)
    }

    private func enqueue() {
        guard let surface, let window = surface.window else { return }
        let elapsed = CACurrentMediaTime() - start
        while queued < count, schedule.times[queued] <= elapsed {
            queued += 1
            // Reverse twice without lifting the fingers. Reversal at the last peak is followed by release.
            let fraction = schedule.times[queued-1] / schedule.duration
            let turns = (releaseZoomed ? 3.0 : 4.0) + (schedule.fast ? 12 : 0)
            let factor = pow(peakFactor, (1 - cos(fraction * turns * .pi)) / 2)
            let delta = factor / previousFactor - 1
            let phase: NSEvent.Phase = queued == 1 ? .began : (queued == count ? .ended : .changed)
            let point = surface.convert(CGPoint(x: x, y: surface.bounds.midY), to: nil)
            guard let event = NSEvent.otherEvent(with: .applicationDefined, location: point, modifierFlags: [],
                                                  timestamp: start + schedule.times[queued-1], windowNumber: window.windowNumber,
                                                  context: nil, subtype: 2107, data1: Int(phase.rawValue),
                                                  data2: Int(bitPattern: UInt(delta.bitPattern))) else { return }
            NSApp.postEvent(event, atStart: false)
            previousFactor = factor
        }
        if queued == count { fputs("all queued. received=\(received)\n", stderr); timer?.invalidate(); timer = nil }
    }

    @objc private func frame(_ display: CADisplayLink) {
        guard let surface, let marker, marker.window === surface.window else { return }
        let now = CACurrentMediaTime()
        let visibleX = surface.convert(.zero, from: marker).x
        let scale = ZoomProbe.shared.readZoom?() ?? 0
        if queued > 1, queued < count {
            if previousSample > 0 { frameIntervals.append((now - previousSample) * 1000) }
            errors.append(abs(visibleX - x))
            if scale != lastScale {
                if lastChange > 0 { geometryIntervals.append((now - lastChange) * 1000) }
                lastChange = now
            }
            appliedScales.append(scale)
        }
        previousSample = now
        lastScale = scale
        // The independent lane marker measures actual window coordinates.
        guard queued == count, now - start > schedule.duration + 0.6 else { return }
        let z = ZoomProbe.shared
        if releaseZoomed, panTestOrigin == nil {
            panTestOrigin = z.physicalX?()
            surface.panHeader?(CGVector(dx: -90, dy: 0))
            return
        }
        if releaseZoomed, now - start < schedule.duration + 0.9 { return }
        display.invalidate()
        let report: [String: Any] = ["events": queued, "received": received, "pinchStarts": pinchStarts, "intervalMS": frameIntervals,
            "zoomChangeIntervalMS": geometryIntervals, "anchorErrorPT": errors, "inputDelayMS": inputDelays,
            "scales": appliedScales, "finalZoom": scale, "expectedFinalZoom": initialScale * (releaseZoomed ? peakFactor : 1),
            "finalAnchorErrorPT": abs(visibleX - (x - (releaseZoomed ? 90 : 0))),
            "settled": z.isPinching?() == false, "panDistance": (z.physicalX?() ?? 0) - (panTestOrigin ?? 0), "captions": z.clipCount?() ?? -1, "playing": z.playing?() ?? false,
            "hz": surface.window?.screen?.maximumFramesPerSecond ?? 0, "finalOffset": z.actualOffset?() ?? -1]
        ZoomProbe.shared.finishReplay(report, on: surface)
    }
}
#endif

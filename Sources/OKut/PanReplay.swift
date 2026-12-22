#if ZOOM_QA
import AppKit
import QuartzCore

/// Replay two directions and a decelerating tail on the native lane viewport or pinned ruler.
@MainActor final class PanReplay: NSObject {
    static let shared = PanReplay()
    var captionDraws = 0
    var waveDraws = 0
    var rulerDraws = 0
    private weak var surface: TimelineTrackpadInput.MonitorView?
    private weak var scrollView: NSScrollView?
    private var startTime = 0.0
    private var previousFrame = 0.0
    private var lastChange = 0.0
    private var previousX = 0.0
    private var firstMarkerPosition = 0.0
    private var queued = 0
    private var intervals: [Double] = []
    private var motionIntervals: [Double] = []
    private var positions: [Double] = []
    private var eventTime = 0.0
    private var maxAlignmentError = 0.0
    private var timer: Timer?
    private let vertical = CommandLine.arguments.contains("--vertical")
    private let header = CommandLine.arguments.contains("--header")
    private let dense = CommandLine.arguments.contains("--dense")
    private let schedule = GestureReplaySchedule()
    private var eventCount: Int { schedule.times.count }
    private var lastTarget: Int32 = 0
    private var travel = 7_000.0
    func start(on view: TimelineTrackpadInput.MonitorView) {
        guard let marker = PinchReplay.shared.marker, let window = view.window else {
            fputs("missing lane marker\n", stderr); NSApp.terminate(nil); return
        }
        surface = view
        scrollView = marker.enclosingScrollView
        guard scrollView != nil else {
            var parent: NSView? = marker
            while let item = parent { fputs("\(type(of: item))\n", stderr); parent = item.superview }
            NSApp.terminate(nil); return
        }
        ZoomProbe.shared.showAudioLanes()
        let probe = ZoomProbe.shared
        let zoom = CommandLine.arguments.contains("--editing-scale") ? 1.0 :
            (CommandLine.arguments.contains("--overview") ? 0.0354 : (dense ? 0.0246 : 0.25))
        if let minimum = probe.minZoom?() {
            probe.writeSlider?(log(zoom / minimum) / log(TimelineLayout.maximumZoom / minimum))
        }
        if CommandLine.arguments.contains("--playing") { probe.play?() }
        let display = view.displayLink(target: self, selector: #selector(frame(_:)))
        let hz = Float(window.screen?.maximumFramesPerSecond ?? 60)
        display.preferredFrameRateRange = .init(minimum: min(60, hz), maximum: hz, preferred: hz)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            let origin = view.convert(CGPoint.zero, from: marker)
            self.firstMarkerPosition = self.vertical ? origin.y : origin.x
            self.captionDraws = 0
            self.waveDraws = 0
            self.rulerDraws = 0
            fputs("native clip=\(String(describing: self.scrollView?.contentView.bounds)) doc=\(String(describing: self.scrollView?.documentView?.frame))\n", stderr)
            if let scroll = self.scrollView, let document = scroll.documentView {
                let viewport = scroll.contentView.bounds.size
                let available = self.vertical ? document.frame.height - viewport.height : document.frame.width - viewport.width
                self.travel = min(self.travel, max(0, floor(available)))
            }
            self.startTime = CACurrentMediaTime()
            display.add(to: .main, forMode: .common)
            let timer = Timer(timeInterval: 0.002, repeats: true) { _ in MainActor.assumeIsolated { self.sendEvents() } }
            self.timer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    private func sendEvents() {
        let elapsed = CACurrentMediaTime() - startTime
        let begin = CACurrentMediaTime()
        while queued < eventCount, schedule.times[queued] <= elapsed {
            let i = queued
            let dx: Int32
            if schedule.fast {
                let progress = schedule.times[i] / schedule.duration
                let target = Int32((travel * (1 - cos(progress * 7 * .pi)) / 2).rounded())
                dx = lastTarget - target
                lastTarget = target
            } else if dense {
                dx = i < 420 ? -2 : (i < 780 || i.isMultiple(of: 2) ? 1 : 0)
            } else {
                dx = i < 420 ? -12 : (i < 780 ? 7 : Int32(max(1, 7 - (i - 780) / 26)))
            }
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                   wheel1: vertical ? dx : 0, wheel2: vertical ? 0 : dx, wheel3: 0) else { return }
            cg.timestamp = UInt64((startTime + schedule.times[i]) * 1_000_000_000)
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            let lift = eventCount * 13 / 16 - 1
            // The CG and AppKit phase enums have different raw values.
            let phase: CGScrollPhase? = i == 0 ? .began : (i < lift ? .changed : (i == lift ? .ended : nil))
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase?.rawValue ?? 0))
            // CG momentum uses begin/continue/end values 1, 2 and 3.
            cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: i <= lift ? 0 : (i == lift + 1 ? 1 : (i == eventCount - 1 ? 3 : 2)))
            if let event = NSEvent(cgEvent: cg) {
                if surface?.routeWheel(event, header: header) != true, let scrollView {
                    let clip = scrollView.contentView
                    var bounds = clip.bounds
                    bounds.origin.x -= event.scrollingDeltaX
                    bounds.origin.y -= event.scrollingDeltaY
                    clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
                    scrollView.reflectScrolledClipView(clip)
                }
            }
            queued += 1
        }
        eventTime += CACurrentMediaTime() - begin
        if queued == eventCount { timer?.invalidate(); timer = nil }
    }
    @objc private func frame(_ display: CADisplayLink) {
        guard let surface, let marker = PinchReplay.shared.marker else { return }
        let now = CACurrentMediaTime()
        let markerPosition = surface.convert(CGPoint.zero, from: marker)
        let x = firstMarkerPosition - (vertical ? markerPosition.y : markerPosition.x)
        let probe = ZoomProbe.shared
        let logical = vertical ? probe.verticalOffset?() : probe.actualOffset?()
        if queued > 0, queued < eventCount {
            if previousFrame > 0 { intervals.append((now - previousFrame) * 1000) }
            if abs(x - previousX) > 0.1 {
                if lastChange > 0 { motionIntervals.append((now - lastChange) * 1000) }
                lastChange = now
            }
            previousFrame = now
            positions.append(x)
        }
        previousX = x
        if let live = logical { maxAlignmentError = max(maxAlignmentError, abs(live - x)) }
        guard queued == eventCount, now - startTime > schedule.duration + 0.75 else { return }
        display.invalidate()
        if CommandLine.arguments.contains("--snapshot"), let host = surface.window?.contentView,
           let output = ZoomProbe.output {
            let rect = host.convert(surface.bounds, from: surface).intersection(host.bounds)
            if let image = host.bitmapImageRepForCachingDisplay(in: rect) {
                host.cacheDisplay(in: rect, to: image)
                try? image.representation(using: .png, properties: [:])?.write(to:
                    URL(fileURLWithPath: output).deletingPathExtension().appendingPathExtension("png"))
            }
        }
        let wasPlaying = ZoomProbe.shared.playing?() ?? false
        let seekError = probe.checkRuler?(vertical ? (probe.actualOffset?() ?? 0) : x, 143) ?? -1
        let report: [String: Any] = ["header": header, "zoom": ZoomProbe.shared.readZoom?() ?? 0, "events": queued, "frameMS": intervals,
            "motionMS": motionIntervals, "positions": positions, "expectedFinal": travel, "final": x, "logical": logical ?? -1,
            "alignmentError": maxAlignmentError, "handlerMS": eventTime * 1000,
            "captionDraws": captionDraws, "waveDraws": waveDraws, "rulerDraws": rulerDraws,
            "captions": ZoomProbe.shared.clipCount?() ?? -1, "playing": wasPlaying, "rulerSeekErrorTicks": seekError]
        if CommandLine.arguments.contains("--check-appearance"), let pan = surface.beginPan?() {
            // Hold the same offset through release so the two lane crops should match pixel for pixel.
            surface.applyPan?(CGPoint(x: max(0, pan.origin.x - 24), y: pan.origin.y))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                self.saveLanes("moving", from: surface)
                surface.endPan?()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    self.saveLanes("idle", from: surface)
                    ZoomProbe.shared.finishReplay(report, on: surface)
                }
            }
        } else {
            ZoomProbe.shared.finishReplay(report, on: surface)
        }
    }

    private func saveLanes(_ phase: String, from surface: NSView) {
        guard let host = surface.window?.contentView, let output = ZoomProbe.output else { return }
        // Exclude the ruler, rail and transient native scroll indicators.
        let crop = CGRect(x: TimelineLayout.headWidth + 12, y: TimelineLayout.rulerHeight + 8,
                          width: surface.bounds.width - TimelineLayout.headWidth - 40,
                          height: surface.bounds.height - TimelineLayout.rulerHeight - 36)
        let rect = host.convert(crop, from: surface).intersection(host.bounds)
        guard let image = host.bitmapImageRepForCachingDisplay(in: rect) else { return }
        host.cacheDisplay(in: rect, to: image)
        try? image.representation(using: .png, properties: [:])?.write(to:
            URL(fileURLWithPath: output).deletingPathExtension().appendingPathExtension(phase + ".png"))
    }
}
#endif

import Foundation
import QuartzCore

/// Opt-in diagnostics for a live gesture in the standalone preview. No project data is collected.
final class GestureDiagnostics {
    enum Kind: String { case pan = "平移", pinch = "捏合" }
    private static let writer = DispatchQueue(label: "okut.gesture-diagnostics", qos: .utility)
    private let kind: Kind
    init(_ kind: Kind) { self.kind = kind }
    static let enabled = CommandLine.arguments.contains("--pinch-diagnostics")
    private var delivered = 0
    private var applied = 0
    private var inputLag: [Double] = []
    private var frameSpacing: [Double] = []
    private var callbackGaps: [Double] = []
    private var previousRefresh: TimeInterval?
    private var eventGaps: [Double] = []
    private var lastApplied: TimeInterval?
    private var previousEvent: TimeInterval?

    func input(_ timestamp: TimeInterval) {
        delivered += 1
        inputLag.append(max(0, ProcessInfo.processInfo.systemUptime - timestamp) * 1000)
        if let t = previousEvent { eventGaps.append((timestamp - t) * 1000) }
        previousEvent = timestamp
    }

    func displayRefresh(at now: TimeInterval) {
        if let previousRefresh { callbackGaps.append((now - previousRefresh) * 1000) }
        previousRefresh = now
    }

    func frame() {
        let now = CACurrentMediaTime()
        applied += 1
        if let lastApplied { frameSpacing.append((now - lastApplied) * 1000) }
        lastApplied = now
    }

    func finish(screenHz: Int) {
        guard delivered > 0 else { return }
        @Sendable func summary(_ values: [Double]) -> [String: Double] {
            let sorted = values.sorted()
            guard let last = sorted.last else { return [:] }
            return ["p50": sorted[sorted.count / 2], "p95": sorted[Int(Double(sorted.count - 1) * 0.95)], "max": last]
        }
        let url = URL.applicationSupportDirectory.appendingPathComponent("OKut/最近一次\(kind.rawValue).json")
        Self.writer.async { [inputLag, eventGaps, frameSpacing, callbackGaps, applied, delivered] in
            let report: [String: Any] = ["events": delivered, "appliedUpdates": applied, "screenHz": screenHz,
                "eventDeliveryMS": summary(inputLag), "eventSpacingMS": summary(eventGaps),
                "displayCallbackMS": summary(callbackGaps), "updateSpacingMS": summary(frameSpacing)]
            guard let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }
}

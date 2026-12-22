import OKutCore
import XCTest

final class TimelineGestureMotionTests: XCTestCase {
    private let period = 1.0 / 120

    func testFastPacketsDeliverTheirExactTotalInOneFrame() {
        var motion = TimelineGestureMotion(CGPoint.zero)
        for i in 1...40 {
            let t = Double(i) / 500
            motion.receive(CGPoint(x: i * 8, y: i), timestamp: t, now: t, framePeriod: period)
        }
        XCTAssertEqual(motion.sample(at: 0.084), CGPoint(x: 320, y: 40))
        XCTAssertNil(motion.sample(at: 0.091))
    }

    func testSparseReversalStartsFromDisplayedPositionAndEndsExactly() throws {
        var motion = TimelineGestureMotion(CGPoint.zero)
        motion.receive(.zero, timestamp: 0, now: 0, framePeriod: period)
        motion.receive(CGPoint(x: 600, y: 20), timestamp: 0.07, now: 0.07, framePeriod: period)
        let a = try XCTUnwrap(motion.sample(at: 0.078))
        let b = try XCTUnwrap(motion.sample(at: 0.094))
        XCTAssertTrue(0 < a.x && a.x < b.x && b.x < 600)
        motion.receive(CGPoint(x: 10, y: 0), timestamp: 0.14, now: 0.14, framePeriod: period)
        let c = try XCTUnwrap(motion.sample(at: 0.147))
        XCTAssertTrue(10 < c.x && c.x < b.x)
        XCTAssertEqual(motion.sample(at: 0.148, finish: true), CGPoint(x: 10, y: 0))
        XCTAssertNil(motion.sample(at: 1))
    }

    func testPeakIndexPreservesExactMaximaAcrossPartialBlocks() {
        for n in [0, 1, 16, 17, 257, 4096, 9137] {
            let peaks = (0..<n).map { Float(($0 * 31) % 997) / 997 }
            let waveform = AudioWaveform(peaks: peaks)
            let scale = max(0.14, (peaks.max() ?? 0) * 1.16)
            for a in stride(from: 0, through: 101, by: 3) {
                for size in [0.0, 0.0001, 0.01, 0.15, 0.95] {
                    let start = Double(a) / 100, end = min(1, start + size)
                    let lo = min(n - 1, Int(min(1, start) * Double(n)))
                    let hi = max(lo + 1, Int(ceil(end * Double(n))))
                    let expected: Float = n == 0 ? 0 : (peaks[lo..<hi].max() ?? 0) / scale
                    XCTAssertEqual(waveform.amplitude(from: start, to: end), Double(expected))
                }
            }
        }
    }

    func testIntermediateZoomKeepsPointerOnSameTime() {
        let start = TimelinePinch(zoom: 0.1, origin: 700, range: 0.01...4, anchor: 330,
                                  viewport: 1100, durationWidth: 76000, tail: 78)
        var target = start
        target.ingest(3)
        for i in 1...10 {
            let v = start.interpolated(toward: target, fraction: Double(i) / 10)
            XCTAssertEqual((v.origin + 330) / v.zoom, (start.origin + 330) / start.zoom, accuracy: 1e-8)
        }
    }
}

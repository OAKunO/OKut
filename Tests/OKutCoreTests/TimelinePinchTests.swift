import OKutCore
import XCTest

final class TimelinePinchTests: XCTestCase {
    func testBurstAndReversalKeepAnchorUnderFingers() {
        var viewport = TimelinePinch(zoom: 1, origin: 3_100, range: 0.02...4, anchor: 517,
                                     viewport: 1_200, durationWidth: 76_000, tail: 78)
        let original = viewport
        for _ in 0..<180 {
            viewport.ingest(0.004)
            XCTAssertEqual((viewport.origin + 517) / viewport.zoom, 3_617, accuracy: 1e-8)
        }
        for _ in 0..<180 { viewport.ingest(1 / 1.004 - 1) }
        XCTAssertEqual(viewport.zoom, original.zoom, accuracy: 1e-10)
        XCTAssertEqual(viewport.origin, original.origin, accuracy: 1e-8)
    }

    func testFitAndMaximumDoNotAccumulateExcessMotion() {
        var viewport = TimelinePinch(zoom: 1, origin: 730, range: 0.02...4, anchor: 900,
                                     viewport: 1_200, durationWidth: 56_000, tail: 78)
        viewport.ingest(-0.999)
        XCTAssertEqual(viewport.zoom, 0.02)
        XCTAssertEqual(viewport.origin, 0)
        viewport.ingest(0.1)
        XCTAssertEqual(viewport.zoom, 0.022, accuracy: 1e-10)
        XCTAssertEqual(viewport.origin, 90, accuracy: 1e-8)
        viewport.ingest(1_000)
        XCTAssertEqual(viewport.zoom, 4)
        viewport.ingest(-0.1)
        XCTAssertEqual(viewport.zoom, 3.6, accuracy: 1e-10)
    }

    func testTinyZoomPacketsFromOverviewRetainAnchorOnceDocumentCanScroll() {
        let anchor = 723.54, viewport = 1167.0, width = 4866.5
        let fit = (viewport - 79) / width
        var pinch = TimelinePinch(zoom: fit, origin: 0, range: fit...4, anchor: anchor,
                                  viewport: viewport, durationWidth: width, tail: 78)
        for _ in 0..<500 { pinch.ingest(0.00001) }
        pinch.ingest(100)
        XCTAssertEqual((pinch.origin + anchor) / pinch.zoom, anchor / fit, accuracy: 1e-7)
    }

    func testReversalJustAboveFitPreservesTheAnchorHiddenByScrollRounding() {
        let fit = 0.1, anchor = 600.0
        var pinch = TimelinePinch(zoom: fit, origin: 0, range: fit...4, anchor: anchor,
                                  viewport: 1079, durationWidth: 10_000, tail: 78)
        for _ in 0..<3 {
            pinch.ingest(2 / pinch.zoom - 1)
            XCTAssertEqual(pinch.origin, anchor * (2 / fit - 1), accuracy: 1e-7)
            pinch.ingest(fit * 1.0005 / pinch.zoom - 1)
            XCTAssertEqual(pinch.origin, 0)
        }
    }

    func testNearRightEdgeAndInvalidInput() {
        var viewport = TimelinePinch(zoom: 1, origin: 8_878, range: 0.02...4, anchor: 0,
                                     viewport: 1_200, durationWidth: 10_000, tail: 78)
        viewport.ingest(-0.5)
        XCTAssertEqual(viewport.origin, 3_878)
        for bad in [Double.nan, .infinity, -1, -2] { viewport.ingest(bad) }
        XCTAssertEqual(viewport.zoom, 0.5)
        XCTAssertEqual(viewport.origin, 3_878)
        viewport.ingest(0.5)
        XCTAssertEqual(viewport.origin, 3_878 * 1.5)
    }
}

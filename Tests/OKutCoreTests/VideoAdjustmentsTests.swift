import XCTest
import OKutCore

final class VideoAdjustmentsTests: XCTestCase {
    func testCurvedKeyframesAreSavedAndRetainTheirMotionAcrossASplit() throws {
        let source = Media(url: URL(fileURLWithPath: "/tmp/curve.mov"), start: 0,
                           duration: 120_000, canvas: .standard, hasAudio: false)
        var draft = Draft()
        let id = draft.append(source)
        draft.editVideo(id) {
            $0.toggleKeys(for: [.rotation, .blur, .opacity], at: 0)
            $0.rotation.edit(100, at: 100_000)
            $0.blur.edit(80, at: 100_000)
            $0.opacity.edit(0, at: 100_000)
            $0.setCurve(KeyframePreset.easeOut.curve, for: .opacity, on: $0.segments(for: .opacity)[0])
            $0.setCurve(KeyframePreset.cubicInOut.curve, for: .rotation, on: $0.segments(for: .rotation)[0])
            $0.setCurve(KeyframePreset.cubicIn.curve, for: .blur, on: $0.segments(for: .blur)[0])
        }
        let original = try XCTUnwrap(draft.clips.first?.videoAdjustments)
        XCTAssertLessThan(original.rotation.value(at: 25_000), 15)
        XCTAssertGreaterThan(original.rotation.value(at: 75_000), 85)
        let split = try XCTUnwrap(draft.split(id, at: 42_000))
        let decoded = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        let first = try XCTUnwrap(decoded.clips.first { $0.id == id }?.videoAdjustments)
        let second = try XCTUnwrap(decoded.clips.first { $0.id == split }?.videoAdjustments)
        for time in stride(from: Int64(0), to: 120_000, by: 2_000) {
            let restored = time < 42_000 ? first.sample(at: time) : second.sample(at: time - 42_000)
            XCTAssertEqual(restored.rotation, original.rotation.value(at: time), accuracy: 0.0001)
            XCTAssertEqual(restored.blur, original.blur.value(at: time), accuracy: 0.0001)
            XCTAssertEqual(restored.opacity, original.opacity.value(at: time), accuracy: 0.0001)
        }
    }

    func testChangingAKeyValueKeepsTheSelectedCurveAndLinksMatchingScaleSegments() {
        var settings = VideoAdjustments()
        XCTAssertTrue(settings.keepsAspectRatio)
        settings.toggleKeys(for: [.width, .height], at: 0)
        settings.scale(width: true, to: 200, at: 60_000)
        let curve = KeyframePreset.cubicIn.curve
        settings.setCurve(curve, for: .width, on: settings.segments(for: .width)[0])
        settings.scale(width: true, to: 140, at: 0)
        XCTAssertEqual(settings.width.keys.first?.outgoing, curve)
        XCTAssertEqual(settings.height.keys.first?.outgoing, curve)
        XCTAssertEqual(settings.width.value(at: 30_000), 147.5, accuracy: 0.0001)
        XCTAssertEqual(settings.height.value(at: 30_000), 147.5, accuracy: 0.0001)
    }

    func testLinkedScaleCombinesIndependentKeyframeTimesAndEditsBothCurves() {
        var settings = VideoAdjustments()
        settings.keepsAspectRatio = false
        settings.toggleKeys(for: [.width], at: 0)
        settings.width.edit(220, at: 60_000)
        settings.setCurve(KeyframePreset.cubicIn.curve, for: .width, on: settings.segments(for: .width)[0])
        settings.toggleKeys(for: [.height], at: 20_000)
        settings.height.edit(160, at: 60_000)
        settings.keepsAspectRatio = true
        let prior = settings

        XCTAssertEqual(settings.linkedScaleKeyTimes, [0, 20_000, 60_000])
        let segment = settings.linkedScaleSegment(from: 20_000, to: 60_000)
        XCTAssertNotNil(segment.curve)
        XCTAssertEqual(settings, prior)
        let easeOut = KeyframePreset.easeOut.curve
        settings.setLinkedScaleCurve(easeOut, on: segment)
        XCTAssertEqual(settings.width.keys.map(\.time), [0, 20_000, 60_000])
        XCTAssertEqual(settings.height.keys.map(\.time), [20_000, 60_000])
        XCTAssertEqual(settings.width.keys[1].outgoing, easeOut)
        XCTAssertEqual(settings.height.keys[0].outgoing, easeOut)
        XCTAssertEqual(settings.width.value(at: 10_000), prior.width.value(at: 10_000), accuracy: 0.0001)
        XCTAssertEqual(settings.width.value(at: 20_000), prior.width.value(at: 20_000), accuracy: 0.0001)
        XCTAssertEqual(settings.height.value(at: 60_000), 160)
    }

    func testLinearKeyframesKeepTheirCurveWhenSplitAndMoved() throws {
        let source = Media(url: URL(fileURLWithPath: "/tmp/picture.mp4"), start: 0,
                           duration: 120_000, canvas: .standard, hasAudio: true)
        var draft = Draft()
        let id = draft.append(source)
        let audio = try XCTUnwrap(draft.audioTracks.first?.placements.first?.id)
        XCTAssertFalse(draft.editVideo(audio) { $0.width.edit(200, at: 0) })

        XCTAssertTrue(draft.editVideo(id) { adjustment in
            adjustment.toggleKeys(for: [.position, .rotation], at: 0)
            adjustment.position.edit(PicturePosition(x: 120, y: -60), at: 96_000)
            adjustment.rotation.edit(270, at: 96_000)
        })
        let before = try XCTUnwrap(draft.clips.first { $0.id == id }?.videoAdjustments)
        let right = try XCTUnwrap(draft.split(id, at: 48_000))
        let leftSettings = try XCTUnwrap(draft.clips.first { $0.id == id }?.videoAdjustments)
        let rightSettings = try XCTUnwrap(draft.clips.first { $0.id == right }?.videoAdjustments)
        XCTAssertEqual(leftSettings.position.value(at: 24_000), before.position.value(at: 24_000))
        XCTAssertEqual(rightSettings.rotation.value(at: 24_000), before.rotation.value(at: 72_000))
        XCTAssertEqual(draft.move(right, to: 180_000)?.clip.videoAdjustments, rightSettings)
        XCTAssertNil(draft.clips.first { $0.id == audio }?.videoAdjustments)

        let saved = try JSONEncoder().encode(draft)
        XCTAssertEqual(try JSONDecoder().decode(Draft.self, from: saved).clips, draft.clips)
    }

    func testRatioLockRespectsBoundsAndWritesBothAnimatedScales() {
        var settings = VideoAdjustments()
        settings.keepsAspectRatio = false
        settings.scale(width: true, to: 150, at: 0)
        settings.keepsAspectRatio = true
        settings.toggleKeys(for: [.width], at: 0)
        settings.scale(width: false, to: 400, at: 60_000)
        XCTAssertEqual(settings.width.value(at: 60_000), 500, accuracy: 0.00001)
        XCTAssertEqual(settings.height.value(at: 60_000), 500.0 / 1.5, accuracy: 0.00001)
        XCTAssertEqual(settings.width.value(at: 0), 150)
        XCTAssertEqual(settings.height.value(at: 0), 100)
        XCTAssertEqual(settings.height.keys.map(\.time), [0, 60_000])
    }

    func testDisablingDefaultRatioLockPersistsWithoutOtherVideoEdits() throws {
        let source = Media(url: URL(fileURLWithPath: "/tmp/picture.mp4"), start: 0,
                           duration: 120_000, canvas: .standard, hasAudio: false)
        var draft = Draft()
        let id = draft.append(source)
        XCTAssertTrue(draft.editVideo(id) { $0.keepsAspectRatio = false })

        let saved = try JSONEncoder().encode(draft)
        var restored = try JSONDecoder().decode(Draft.self, from: saved)
        XCTAssertEqual(restored.clips.first?.videoAdjustments?.keepsAspectRatio, false)
        XCTAssertTrue(restored.editVideo(id) { $0 = VideoAdjustments() })
        XCTAssertNil(restored.clips.first?.videoAdjustments)
    }

    func testAddingAKeyKeepsTheCurrentValueAndRemovingLastKeyKeepsItsValue() {
        var settings = VideoAdjustments()
        settings.rotation.edit(45, at: 0)
        settings.toggleKeys(for: [.rotation], at: 0)
        settings.rotation.edit(135, at: 60_000)
        settings.toggleKeys(for: [.rotation], at: 30_000)
        XCTAssertEqual(settings.rotation.keys.map(\.value), [45, 90, 135])
        settings.toggleKeys(for: [.rotation], at: 0)
        settings.toggleKeys(for: [.rotation], at: 60_000)
        settings.toggleKeys(for: [.rotation], at: 30_000)
        XCTAssertTrue(settings.rotation.keys.isEmpty)
        XCTAssertEqual(settings.rotation.value(at: 99_000), 90)
    }

    func testCanvasAlignmentUsesScaledAndRotatedBounds() {
        var settings = VideoAdjustments()
        settings.keepsAspectRatio = false
        settings.scale(width: true, to: 50, at: 0)
        settings.rotation.edit(90, at: 0)
        let source = CGSize(width: 200, height: 100)
        let canvas = CGSize(width: 640, height: 360)
        let position = PictureAlignment.right.position(for: settings.sample(at: 0), source: source, canvas: canvas)
        XCTAssertEqual(position.x, 160, accuracy: 0.00001)
        let lower = PictureAlignment.bottom.position(for: settings.sample(at: 0), source: source, canvas: canvas)
        XCTAssertEqual(lower.y, 20, accuracy: 0.00001)
    }

    func testFrameRateChangeKeepsKeysOnTheNewGrid() throws {
        let source = Media(url: URL(fileURLWithPath: "/tmp/picture.mp4"), start: 0,
                           duration: 120_000, canvas: .standard, hasAudio: false)
        var draft = Draft()
        let id = draft.append(source)
        draft.editVideo(id) {
            $0.toggleKeys(for: [.rotation], at: 2_000)
            $0.rotation.edit(90, at: 4_000)
        }
        draft.setCustomCanvas(Canvas(width: 640, height: 360, frameTicks: 2500))
        let edited = try XCTUnwrap(draft.clips.first?.videoAdjustments)
        XCTAssertEqual(edited.rotation.keys.map(\.time), [2500, 5000])
        XCTAssertEqual(edited.rotation.keys.map(\.value), [0, 90])
    }
}

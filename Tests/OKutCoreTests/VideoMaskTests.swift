import CoreImage
import XCTest
@testable import OKutCore

final class VideoMaskTests: XCTestCase {
    private let width = 200
    private let height = 120
    private let context = CIContext(options: [.useSoftwareRenderer: true])

    func testPreviewChromaHitAreaFollowsForegroundAndMask() throws {
        let frame = CGRect(x: 0, y: 0, width: 100, height: 100)
        let green = CIImage(color: CIColor(red: 0, green: 1, blue: 0)).cropped(to: frame)
        let upper = CIImage(color: .white).cropped(to: CGRect(x: 14, y: 65, width: 20, height: 30))
        let lower = CIImage(color: .white).cropped(to: CGRect(x: 64, y: 10, width: 20, height: 30))
        let image = upper.composited(over: lower.composited(over: green))
        let chroma = ChromaKeySettings()
        XCTAssertNil(PreviewForegroundHitArea(image: green, chroma: chroma))
        let hit = try XCTUnwrap(PreviewForegroundHitArea(image: image, chroma: chroma))
        XCTAssertTrue(hit.contains(CGPoint(x: 0.24, y: 0.18)))
        XCTAssertTrue(hit.contains(CGPoint(x: 0.74, y: 0.75)))
        XCTAssertFalse(hit.contains(CGPoint(x: 0.5, y: 0.5)))
        XCTAssertFalse(hit.contains(CGPoint(x: 1, y: 1)))
        XCTAssertEqual(hit.bounds.minY, 0.05, accuracy: 0.01)

        let mask = VideoMaskSettings(shape: .linear).image(in: frame.size)
        let masked = try XCTUnwrap(PreviewForegroundHitArea(image: image, chroma: chroma, mask: mask))
        XCTAssertTrue(masked.contains(CGPoint(x: 0.24, y: 0.18)))
        XCTAssertFalse(masked.contains(CGPoint(x: 0.74, y: 0.75)))
    }

    func testPreviewChromaCoordinatesFollowPositionScaleAndRotation() {
        let source = CGSize(width: 100, height: 50)
        let canvas = CGSize(width: 400, height: 400)
        var settings = VideoAdjustments()
        settings.width.edit(50, at: 0)
        settings.position.edit(PicturePosition(x: 17, y: 33), at: 0)
        settings.rotation.edit(90, at: 0)
        let transform = settings.sample(at: 0).previewTransform(source: source, canvas: canvas)
        let point = CGPoint(x: 0.75, y: 0.25)
        let displayed = point.applying(transform)
        XCTAssertEqual(displayed.x, 267, accuracy: 0.001)
        XCTAssertEqual(displayed.y, 283, accuracy: 0.001)
        XCTAssertEqual(displayed.applying(transform.inverted()).x, point.x, accuracy: 0.001)
        XCTAssertEqual(displayed.applying(transform.inverted()).y, point.y, accuracy: 0.001)
    }

    func testKeyedPreviewHitMatchesRenderedForegroundAfterMoving() throws {
        let canvas = CGSize(width: width, height: height)
        let green = CIImage(color: CIColor(red: 0, green: 1, blue: 0)).cropped(to: CGRect(origin: .zero, size: canvas))
        let marker = CIImage(color: .white).cropped(to: CGRect(x: 35, y: 76, width: 12, height: 10))
        let source = marker.composited(over: green)
        let chroma = ChromaKeySettings()
        let hit = try XCTUnwrap(PreviewForegroundHitArea(image: source, chroma: chroma))
        let layer = PictureLayer(source: .image(source), clipID: UUID(), position: 0, sourceSize: canvas, sourceTransform: .identity)
        var settings = VideoAdjustments()
        for offset in [PicturePosition(x: 23, y: -18), PicturePosition(x: -16, y: 24)] {
            settings.position.edit(offset, at: 0)
            let transform = settings.sample(at: 0).previewTransform(source: canvas, canvas: canvas)
            let target = CGPoint(x: 41 + offset.x, y: 39 + offset.y)
            XCTAssertTrue(hit.contains(target.applying(transform.inverted())))

            let image = layer.image(source, at: 0, in: canvas, settings: settings, chromaKey: ChromaKeyLookup(settings: chroma), mask: nil)
            var pixel = [UInt8](repeating: 0, count: 4)
            let sample = CGRect(x: target.x, y: canvas.height - target.y, width: 1, height: 1)
            context.render(image, toBitmap: &pixel, rowBytes: 4, bounds: sample, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            XCTAssertGreaterThan(pixel[3], 240)
        }
    }

    func testSixShapesKeepTheirOwnRegions() {
        let linear = alphas(VideoMaskSettings(shape: .linear))
        XCTAssertEqual(alpha(linear, 0, 45), 255)
        XCTAssertEqual(alpha(linear, 0, -45), 0)

        let mirror = alphas(VideoMaskSettings(shape: .mirror))
        XCTAssertEqual(alpha(mirror, 80, 0), 255)
        XCTAssertEqual(alpha(mirror, 0, 40), 0)
        XCTAssertEqual(alpha(mirror, 0, -40), 0)

        let circle = alphas(VideoMaskSettings(shape: .circle))
        XCTAssertEqual(alpha(circle, 0, 27), 255)
        XCTAssertEqual(alpha(circle, 45, 25), 0)

        let rectangle = alphas(VideoMaskSettings(shape: .rectangle))
        XCTAssertEqual(alpha(rectangle, 45, 25), 255)
        XCTAssertEqual(alpha(rectangle, 60, 25), 0)

        let triangle = alphas(VideoMaskSettings(shape: .triangle))
        XCTAssertEqual(alpha(triangle, 39, -23), 255)
        XCTAssertEqual(alpha(triangle, 39, 23), 0)

        var text = VideoMaskSettings(shape: .text)
        text.text = "OKut 文字"
        let letters = alphas(text)
        XCTAssertGreaterThan(letters.filter { $0 > 192 }.count, 100)
        XCTAssertLessThan(letters.filter { $0 > 0 }.count, (width * height) / 2)
        text.text = " "
        XCTAssertTrue(alphas(text).allSatisfy { $0 == 0 })
        text.inverted = true
        XCTAssertTrue(alphas(text).allSatisfy { $0 == 255 })
    }

    func testRotationOffsetFeatherAndInversion() {
        var settings = VideoMaskSettings(shape: .linear)
        settings.rotation = 90
        settings.setPosition(PicturePosition(x: 20))
        settings.feather = 20
        let pixels = alphas(settings)
        XCTAssertEqual(alpha(pixels, 0, 40), 0)
        XCTAssertEqual(alpha(pixels, 40, -40), 255)
        let edge = alpha(pixels, 20, 0)
        XCTAssertGreaterThan(edge, 35)
        XCTAssertLessThan(edge, 220)
        settings.inverted = true
        let inverse = alphas(settings)
        XCTAssertEqual(alpha(inverse, 0, 40), 255)
        XCTAssertEqual(alpha(inverse, 40, -40), 0)
        XCTAssertEqual(Int(alpha(inverse, 20, 0)) + Int(edge), 255, accuracy: 2)

        settings = VideoMaskSettings(shape: .rectangle)
        settings.feather = 20
        let feathered = alphas(settings)
        XCTAssertGreaterThan(alpha(feathered, 58, 0), 0)
        XCTAssertLessThan(alpha(feathered, 55, 0), 255)
    }

    func testPixelPositionsPreserveLegacyMasksAndStayFixedWhenTheCanvasChanges() throws {
        let json = Data(#"{"shape":"linear","x":10,"y":-25,"width":56,"height":56,"rotation":0,"feather":0,"inverted":false,"text":"文字"}"#.utf8)
        var mask = try JSONDecoder().decode(VideoMaskSettings.self, from: json)
        let source = CGSize(width: 300, height: 180)
        let reference = VideoMaskSettings.referenceSize(source: source, canvas: CGSize(width: 200, height: 200))
        let offset = mask.position(in: reference)
        XCTAssertEqual(offset, PicturePosition(x: 20, y: -30))
        let legacy = alphas(mask)
        XCTAssertEqual(alpha(legacy, 0, -35), 0)
        XCTAssertEqual(alpha(legacy, 0, -25), 255)
        mask.setPosition(offset)
        XCTAssertEqual(alphas(mask), legacy)

        let saved = try JSONDecoder().decode(VideoMaskSettings.self, from: JSONEncoder().encode(mask))
        let larger = VideoMaskSettings.referenceSize(source: source, canvas: CGSize(width: 400, height: 400))
        XCTAssertEqual(saved.position(in: larger), offset)
    }

    func testMaskPersistsAndFollowsBothHalvesOfASplit() throws {
        var draft = Draft()
        let clip = draft.append(Media(url: URL(fileURLWithPath: "/tmp/masked-video.mov"), start: 0,
                                      duration: 240_000, canvas: .standard, hasAudio: false))
        var mask = VideoMaskSettings(shape: .triangle)
        mask.setPosition(PicturePosition(x: -120, y: 30))
        mask.feather = 15
        mask.inverted = true
        XCTAssertTrue(draft.editVideo(clip) { $0.mask = mask })
        XCTAssertEqual(VideoPicture.settings(in: draft).adjustments[clip]?.mask, mask)
        let tail = try XCTUnwrap(draft.split(clip, at: 120_000))
        let reopened = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        XCTAssertEqual(reopened.clips.first { $0.id == clip }?.videoAdjustments?.mask, mask)
        XCTAssertEqual(reopened.clips.first { $0.id == tail }?.videoAdjustments?.mask, mask)
    }

    private func alphas(_ settings: VideoMaskSettings) -> [UInt8] {
        let bounds = CGRect(x: -width / 2, y: -height / 2, width: width, height: height)
        let mask = settings.image(in: bounds.size)
        let image = mask.apply(to: CIImage(color: .white).cropped(to: bounds), in: bounds)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBytes {
            context.render(image, toBitmap: $0.baseAddress!, rowBytes: width * 4, bounds: bounds,
                           format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        }
        return stride(from: 3, to: pixels.count, by: 4).map { pixels[$0] }
    }

    private func alpha(_ pixels: [UInt8], _ x: Int, _ y: Int) -> UInt8 {
        // Bitmap rows start at the top, but mask coordinates increase upward.
        pixels[(height / 2 - y - 1) * width + width / 2 + x]
    }
}

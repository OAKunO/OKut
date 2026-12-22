import AVFoundation
import CoreImage
import simd
import XCTest
@testable import OKutCore

final class PicturePerspectiveTests: XCTestCase {
    func testSixIndependentTracksAndAbsolutePinCoordinatesAfterReopenAndSplit() throws {
        let source = Media(url: URL(fileURLWithPath: "/tmp/tilt.mov"), start: 0,
                           duration: 180_000, canvas: .standard, hasAudio: true)
        let size = CGSize(width: 1920, height: 1080)
        var draft = Draft()
        let id = draft.append(source)
        func patch(_ values: [String: Any], at time: Int64) throws {
            try draft.setMCPClipProperties(id, fields: MCPFields(["perspective": values]), localTime: time)
        }
        try draft.setMCPClipProperties(id, fields: MCPFields(["video": ["rotation": 12, "x": 85, "scaleWidth": 110]]), localTime: 0)
        try patch(["tiltHorizontal": 15, "tiltVertical": -17], at: 0)
        for axis in TiltAxis.allCases {
            try draft.editMCPKeyframe(id, property: axis.rawValue, time: 0, end: nil, enabled: true, curve: nil)
            try patch([axis.rawValue: 32], at: 80_000)
        }
        let settings = try XCTUnwrap(draft.clips.first?.videoAdjustments)
        let before = settings.quad(at: 80_000, source: size, canvas: size)
        for (index,pin) in PerspectivePin.allCases.enumerated() {
            try draft.editMCPKeyframe(id, property: pin.rawValue, time: 0, end: nil, enabled: true, curve: nil)
            try patch([pin.rawValue: ["y": Double(index)*100 + 24]], at: 80_000)
        }
        let names = TiltAxis.allCases.map(\.rawValue) + PerspectivePin.allCases.map(\.rawValue)
        for name in names {
            try draft.editMCPKeyframe(id, property: name, time: 0, end: 80_000, enabled: nil, curve: KeyframePreset.cubicInOut.curve)
        }
        let updated = try XCTUnwrap(draft.clips.first?.videoAdjustments)
        let quad = updated.quad(at: 80_000, source: size, canvas: size)
        for (index,pin) in PerspectivePin.allCases.enumerated() {
            XCTAssertEqual(quad[pin].x, before[pin].x, accuracy: 1e-6)
            XCTAssertEqual(quad[pin].y, Double(index)*100 + 24, accuracy: 1e-6)
        }
        XCTAssertThrowsError(try patch(["tiltHorizontal": 86], at: 0))
        let tailID = try XCTUnwrap(draft.split(id, at: 40_000))
        let restored = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        let tail = try XCTUnwrap(restored.clips.first { $0.id == tailID }?.videoAdjustments)
        for t in stride(from: Int64(0), through: 60_000, by: 4_000) {
            let real = tail.quad(at: t, source: size, canvas: size)
            let expected = updated.quad(at: 40_000 + t, source: size, canvas: size)
            for pin in PerspectivePin.allCases {
                XCTAssertEqual(real[pin].x, expected[pin].x, accuracy: 0.002)
                XCTAssertEqual(real[pin].y, expected[pin].y, accuracy: 0.002)
            }
        }
    }

    func testInverseProjectionAndFoldedHitTesting() throws {
        let p: [PerspectivePin: CGPoint] = [.pinTopLeft: .init(x: 12,y: -18), .pinTopRight: .init(x: 91,y: 20),
                                            .pinBottomLeft: .init(x: 0,y: 130), .pinBottomRight: .init(x: 107,y: 81)]
        let quad = PerspectiveQuad { p[$0]! }
        let inverse = try XCTUnwrap(quad.inverseProjection())
        for pin in PerspectivePin.allCases {
            let dest = quad[pin], uv = inverse * SIMD3(dest.x, dest.y, 1)
            XCTAssertEqual(uv.x/uv.z, pin.unit.x, accuracy: 1e-8)
            XCTAssertEqual(uv.y/uv.z, pin.unit.y, accuracy: 1e-8)
        }
        let fold = PerspectiveQuad { $0 == .pinTopRight ? CGPoint(x: -14, y: 125) : p[$0]! }
        XCTAssertFalse(fold.isConvex)
        XCTAssertNotNil(fold.foldedSourcePoint(at: fold.bottomRight))
    }

    func testFoldedQuadRendersBothTrianglesWithTransparentSurroundings() {
        let context = CIContext(), space = CGColorSpaceCreateDeviceRGB()
        let canvas = CGSize(width: 100, height: 100)
        let rect = CGRect(origin: .zero, size: canvas)
        let source = CIImage(color: .red).cropped(to: rect)
        let corners: [PerspectivePin: CGPoint] = [.pinTopLeft: .init(x: 10, y: 10), .pinTopRight: .init(x: 80, y: 87),
                                                  .pinBottomLeft: .init(x: 10, y: 90), .pinBottomRight: .init(x: 80, y: 13)]
        let pins = PerspectiveQuad { corners[$0]! }
        XCTAssertFalse(pins.isConvex)
        let image = pins.render(source, source: rect, canvas: canvas).cropped(to: rect)
        for p in [CGPoint(x: 19, y: 29), CGPoint(x: 68, y: 38), CGPoint(x: 94, y: 93)] {
            var pixel = [UInt8](repeating: 0, count: 4)
            context.render(image, toBitmap: &pixel, rowBytes: 4,
                           bounds: CGRect(x: p.x, y: canvas.height-p.y-1, width: 1, height: 1), format: .RGBA8, colorSpace: space)
            let covered = pins.foldedSourcePoint(at: p) != nil
            XCTAssertEqual(pixel[3] > 180, covered)
        }
    }

    @MainActor func testKeyframedPinReachesPreviewAndEncodedMovie() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("TwoColors.png")
        let context = CIContext(), space = CGColorSpaceCreateDeviceRGB()
        let rect = CGRect(x: 0, y: 0, width: 160, height: 90)
        let background = CIImage(color: .blue).cropped(to: rect)
        let upper = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 45, width: 160, height: 45))
        try context.writePNGRepresentation(of: upper.composited(over: background), to: url, format: .RGBA8, colorSpace: space)
        var draft = Draft()
        let id = draft.append(try await MediaEngine.inspect(url))
        let preview = try await MediaEngine.preparePreview(draft)
        try draft.editMCPKeyframe(id, property: "pinTopRight", time: 0, end: nil, enabled: true, curve: nil)
        try draft.setMCPClipProperties(id, fields: MCPFields(["perspective": ["pinTopRight": ["x": 100, "y": 20]]]), localTime: 60_000)
        XCTAssertTrue(preview.updatePicture(from: draft))
        let output = folder.appendingPathComponent("Perspective.mp4")
        try await MediaEngine.export(MediaEngine.makeExporter(try await MediaEngine.render(draft)), to: output)
        let previewFrames = AVAssetImageGenerator(asset: preview.item.asset)
        previewFrames.videoComposition = try XCTUnwrap(preview.item.videoComposition)
        for generator in [previewFrames, AVAssetImageGenerator(asset: AVURLAsset(url: output))] {
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            for time: Int64 in [0, 60_000] {
                let image = CIImage(cgImage: try await generator.image(at: EditTime.cm(time)).image)
                func pixel(_ x: Int, _ y: Int) -> [UInt8] {
                    var bytes = [UInt8](repeating: 0, count: 4)
                    context.render(image, toBitmap: &bytes, rowBytes: 4, bounds: CGRect(x: x,y: y,width: 1,height: 1),
                                   format: .RGBA8, colorSpace: space)
                    return bytes
                }
                let top = pixel(145,80)
                if time == 0 { XCTAssertGreaterThan(top[0], 180) } else { XCTAssertLessThan(top[0], 30) }
                XCTAssertGreaterThan(pixel(10,80)[0], 180)
                XCTAssertGreaterThan(pixel(135,8)[2], 180)
            }
        }
    }
}

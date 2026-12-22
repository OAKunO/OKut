import AVFoundation
import CoreImage
import XCTest
@testable import OKutCore

final class ColorGradeTests: XCTestCase {
    private let space = CGColorSpace(name: CGColorSpace.sRGB)!
    private let context = CIContext()
    private let cube = """
        TITLE "Swap red and blue"
        LUT_3D_SIZE 2
        0 0 0
        0 0 1
        0 1 0
        0 1 1
        1 0 0
        1 0 1
        1 1 0
        1 1 1
        """

    private func pixels(_ image: CIImage) -> [UInt8] {
        let width = Int(image.extent.width), height = Int(image.extent.height)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        context.render(image, toBitmap: &bytes, rowBytes: width * 4, bounds: image.extent, format: .RGBA8, colorSpace: space)
        return bytes
    }

    func testEveryAdjustmentChangesPixelsAndBypassPreservesInput() {
        let size = 32
        var bytes: [UInt8] = []
        for y in 0..<size {
            for x in 0..<size {
                let base = (x * 6 + y * 13) % 231
                bytes += [UInt8(base), UInt8(base + 12), UInt8(base + 22), 255]
            }
        }
        let input = CIImage(bitmapData: Data(bytes), bytesPerRow: size * 4,
                            size: CGSize(width: size, height: size), format: .RGBA8, colorSpace: space)
        let baseline = pixels(input)
        for p in GradeParameter.adjustments {
            var grade = ColorGrade()
            grade[p].edit(80, at: 0)
            let graded = pixels(grade.apply(to: input, at: 0, frame: 0))
            XCTAssertGreaterThan(zip(graded, baseline).filter { abs(Int($0) - Int($1)) > 2 }.count, 8, p.rawValue)
            grade.enabled = false
            XCTAssertEqual(pixels(grade.apply(to: input, at: 0, frame: 0)), baseline, p.rawValue)
        }
        var grain = ColorGrade()
        grain[.grain].edit(80, at: 0)
        let first = pixels(grain.apply(to: input, at: 0, frame: 1))
        XCTAssertEqual(first, pixels(grain.apply(to: input, at: 0, frame: 1)))
        XCTAssertNotEqual(first, pixels(grain.apply(to: input, at: 2000, frame: 2)))
    }

    func testCubeOrderingDomainAlphaAndIntensity() throws {
        let domain = cube.replacingOccurrences(of: "LUT_3D_SIZE 2", with: "LUT_3D_SIZE 2\r\nDOMAIN_MIN 0.25 0 0\nDOMAIN_MAX 0.75 1 1 # red domain")
        let lut = try ColorLUT(name: "swap.cube", content: "\u{FEFF}" + domain)
        XCTAssertEqual(try JSONDecoder().decode(ColorLUT.self, from: JSONEncoder().encode(lut)), lut)
        // Premultiplied sRGB input: red = 0.75, alpha = 0.5.
        let input = CIImage(bitmapData: Data([96, 0, 0, 128, 0, 0, 0, 0]), bytesPerRow: 8,
                            size: CGSize(width: 2, height: 1), format: .RGBA8, colorSpace: space)
        var grade = ColorGrade()
        grade.lut = lut
        let full = pixels(grade.apply(to: input, at: 0, frame: 0))
        XCTAssertLessThan(full[0], 4)
        XCTAssertGreaterThan(full[2], 123)
        XCTAssertEqual(full[3], 128, accuracy: 1)
        XCTAssertEqual(Array(full[4...]), [0, 0, 0, 0])
        grade[.lutIntensity].edit(50, at: 0)
        let half = pixels(grade.apply(to: input, at: 0, frame: 0))
        XCTAssertEqual(half[0], 48, accuracy: 3)
        XCTAssertEqual(half[2], 64, accuracy: 3)
        grade[.lutIntensity].edit(0, at: 0)
        XCTAssertEqual(pixels(grade.apply(to: input, at: 0, frame: 0)), pixels(input))
        for bad in [cube + "\n0 0 0", cube.replacingOccurrences(of: "1 1 1", with: ""),
                    cube.replacingOccurrences(of: "1 1 1", with: "1 nan 1"),
                    cube.replacingOccurrences(of: "LUT_3D_SIZE 2", with: "DOMAIN_MAX -1 1 1\nLUT_3D_SIZE 2")] {
            XCTAssertThrowsError(try ColorLUT(name: "bad.cube", content: bad))
        }
    }

    func testMCPRangeCurvesSplitResetAndOldDraft() throws {
        let source = Media(url: URL(fileURLWithPath: "/tmp/grade.mp4"), start: 0,
                           duration: 120_000, canvas: .standard, hasAudio: true)
        var draft = Draft()
        let id = draft.append(source)
        // Decode a pre-grade clip with existing video settings.
        draft.editVideo(id) { $0.position.edit(.init(x: 10, y: 10), at: 0) }
        draft = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        XCTAssertEqual(draft.clips.first?.videoAdjustments?.grade, ColorGrade())
        func patch(_ fields: [String: Any], at time: Int64 = 0) throws {
            try draft.setMCPClipProperties(id, fields: MCPFields(["color": fields]), localTime: time)
        }
        try draft.editMCPKeyframe(id, property: "color", time: 0, end: nil, enabled: true, curve: nil)
        for p in GradeParameter.adjustments {
            XCTAssertEqual(draft.clips[0].videoAdjustments?.keyTimes(for: .grade(p)), [0])
        }
        try patch(["brightness": 80], at: 100_000)
        try draft.editMCPKeyframe(id, property: "brightness", time: 0, end: 100_000, enabled: nil, curve: KeyframePreset.cubicIn.curve)
        XCTAssertThrowsError(try patch(["brightness": 101, "grain": 40]))
        XCTAssertThrowsError(try patch(["grain": -1]))
        let audio = try XCTUnwrap(draft.audioTracks.first?.placements.first)
        XCTAssertThrowsError(try draft.setMCPClipProperties(audio.id, fields: MCPFields(["color": ["tint": 50]]), localTime: 0))
        let before = try XCTUnwrap(draft.clips[0].videoAdjustments?.grade)
        XCTAssertEqual(before[.grain].value(at: 0), 0)
        XCTAssertEqual(before[.brightness].value(at: 50_000), 10, accuracy: 0.001)
        try draft.setMCPClipProperties(id, fields: MCPFields(["video": ["reset": true]]), localTime: 0)
        XCTAssertEqual(draft.clips[0].videoAdjustments?.grade, before)
        let tail = try XCTUnwrap(draft.split(id, at: 40_000))
        let after = try XCTUnwrap(draft.placements.first { $0.id == tail }?.clip.videoAdjustments?.grade)
        XCTAssertEqual(after[.brightness].value(at: 10_000), before[.brightness].value(at: 50_000), accuracy: 0.001)
        try patch(["reset": true])
        XCTAssertFalse(draft.clips[0].videoAdjustments?.affectsPicture ?? false)
    }

    @MainActor func testSavedLUTAndKeyframesReachPreviewAndMP4() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Red.png")
        let image = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: 160, height: 90))
        try context.writePNGRepresentation(of: image, to: url, format: .RGBA8, colorSpace: space)
        let lutURL = folder.appendingPathComponent("Swap.cube")
        try cube.write(to: lutURL, atomically: true, encoding: .utf8)
        var draft = Draft()
        let id = draft.append(try await MediaEngine.inspect(url))
        let preview = try await MediaEngine.preparePreview(draft)
        let lut = try ColorLUT.read(lutURL)
        draft.editVideo(id) {
            $0.grade.lut = lut
            $0.grade[.lutIntensity].edit(0, at: 0)
            $0.toggleKeys(for: [.grade(.lutIntensity)], at: 0)
            $0.grade[.lutIntensity].edit(100, at: 60_000)
        }
        let store = DraftStore(url: folder.appendingPathComponent("OKut.json"))
        try store.save(draft)
        try FileManager.default.removeItem(at: lutURL)
        let reopened = try store.load()
        XCTAssertEqual(reopened.clips[0].videoAdjustments, draft.clips[0].videoAdjustments)
        XCTAssertTrue(preview.updatePicture(from: reopened))
        let output = folder.appendingPathComponent("Graded.mp4")
        try await MediaEngine.export(MediaEngine.makeExporter(try await MediaEngine.render(reopened)), to: output)
        let previewFrames = AVAssetImageGenerator(asset: preview.item.asset)
        previewFrames.videoComposition = try XCTUnwrap(preview.item.videoComposition)
        for frames in [previewFrames, AVAssetImageGenerator(asset: AVURLAsset(url: output))] {
            frames.requestedTimeToleranceBefore = .zero
            frames.requestedTimeToleranceAfter = .zero
            for (time, red) in [(Int64(0), true), (60_000, false)] {
                let bitmap = try await frames.image(at: EditTime.cm(time)).image
                let rgba = pixels(CIImage(cgImage: bitmap).cropped(to: CGRect(x: 80, y: 45, width: 1, height: 1)))
                XCTAssertGreaterThan(rgba[red ? 0 : 2], 200)
                XCTAssertLessThan(rgba[red ? 2 : 0], 30)
            }
        }
    }
}

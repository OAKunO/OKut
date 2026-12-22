import AVFoundation
import CoreImage
import Foundation
import XCTest
@testable import OKutCore

final class EditingProjectExportTests: XCTestCase {
    func testExportsSiblingsForFolderAndLegacyDrafts() {
        let root = URL(fileURLWithPath: "/tmp/OKut Export", isDirectory: true)
        let project = root.appendingPathComponent("第一期", isDirectory: true).appendingPathComponent("OKut.json")
        XCTAssertEqual(DraftStore(url: project).defaultExportDirectory.path, root.path)
        XCTAssertEqual(DraftStore(url: root.appendingPathComponent("Draft.json")).defaultExportDirectory.path, root.path)
    }

    func testTrimmedRetimeKeepsItsMediaOriginAndEditRange() throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        try Data([1]).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        var draft = Draft()
        let id = draft.append(Media(url: source, start: 0, duration: 240_000, canvas: .standard, hasAudio: false))
        _ = draft.trim(id, edge: .leading, to: 60_000)
        _ = draft.move(id, to: 0)
        _ = draft.editSpeed(id) { $0.rate = Keyframed(2) }
        let xml = try FCPXMLProject.data(EditingTimeline(draft), name: draft.name)
        let doc = try XMLDocument(data: xml)
        let clip = "//spine/clip[@start='1/1s' and @duration='3/2s']"
        XCTAssertEqual(try doc.nodes(forXPath: clip + "/timeMap/@preservesPitch").first?.stringValue, "1")
        XCTAssertEqual(try doc.nodes(forXPath: clip + "/timeMap/timept/@time").compactMap(\.stringValue), ["0/1s","1/1s","5/2s"])
        XCTAssertEqual(try doc.nodes(forXPath: clip + "/timeMap/timept/@value").compactMap(\.stringValue), ["0/1s","1/1s","4/1s"])
        XCTAssertEqual(try doc.nodes(forXPath: clip + "/video[@start='0/1s' and @duration='4/1s']").count, 1)
        draft.setChangesPitch(true, for: id)
        let shifted = try XMLDocument(data: FCPXMLProject.data(EditingTimeline(draft), name: draft.name))
        XCTAssertEqual(try shifted.nodes(forXPath: clip + "/timeMap/@preservesPitch").first?.stringValue, "0")
    }

    func testLayeredExportsKeepRealAlphaEditableTextAndCompleteSources() async throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        let size = CGRect(x: 0, y: 0, width: 320, height: 180)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = CIContext()
        func image(_ name: String, _ pixels: CIImage) async throws -> Media {
            let path = folder.appendingPathComponent(name + ".png")
            try context.writePNGRepresentation(of: pixels.cropped(to: size), to: path, format: .RGBA8, colorSpace: space)
            return try await MediaEngine.inspect(path)
        }
        let base = try await image("口播", CIImage(color: .blue))
        let foreground = CIImage(color: .red).cropped(to: CGRect(x: 100, y: 60, width: 120, height: 60))
        let keyed = try await image("绿幕", foreground.composited(over: CIImage(color: .green)))
        var draft = Draft()
        let main = draft.append(base)
        let track = try XCTUnwrap(draft.track(for: main)?.id)
        let overlay = try XCTUnwrap(draft.insert([keyed], at: TimelineDrop(destination: .newTrack(before: track), position: 60_000)))
        _ = draft.trim(overlay.id, edge: .trailing, to: 90_000)
        XCTAssertTrue(draft.editVideo(overlay.id) {
            var key = ChromaKeySettings()
            key.enabled = true
            $0.chromaKey = key
        })
        let title = draft.addText(at: 0)
        _ = draft.editText(title.id) { $0.content = "带阴影的文字"; $0.shadow = true; $0.shadowStrength = 65 }
        _ = draft.trim(title.id, edge: .trailing, to: 20_000)

        for format: ExportFormat in [.jianying, .resolve, .finalCut] {
            let output = folder.appendingPathComponent("效果" + format.suffix)
            try await EditingProjectExport.write(draft, format: format, to: output)
            let overlayURL: URL
            if format == .jianying {
                let info = try Data(contentsOf: output.appendingPathComponent("draft_info.json"))
                XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("draft_content.json")), info)
                let document = try XCTUnwrap(JSONSerialization.jsonObject(with: info) as? [String: Any])
                let tracks = try XCTUnwrap(document["tracks"] as? [[String: Any]])
                XCTAssertEqual(tracks.compactMap { $0["type"] as? String }, ["video", "video", "video", "text"])
                XCTAssertEqual(tracks.last?["attribute"] as? Int, 1)
                let entry = try XCTUnwrap((tracks[1]["segments"] as? [[String: Any]])?.first)
                let materials = try XCTUnwrap(document["materials"] as? [String: [[String: Any]]])
                let videos = try XCTUnwrap(materials["videos"])
                let rendered = try XCTUnwrap(videos.first { ($0["id"] as? String) == entry["material_id"] as? String })
                overlayURL = output.appendingPathComponent(try XCTUnwrap(rendered["path"] as? String))
                let backup = try XCTUnwrap(videos.first { $0["name"] as? String == "绿幕.png" })
                let copy = output.appendingPathComponent(try XCTUnwrap(backup["path"] as? String))
                XCTAssertEqual(try Data(contentsOf: copy), try Data(contentsOf: XCTUnwrap(keyed.url)))
            } else {
                let doc = try XMLDocument(contentsOf: output)
                let overlayPath = "//clip[@name='绿幕' and @duration='1/2s' and @offset='1/1s']"
                let ref = try XCTUnwrap(doc.nodes(forXPath: overlayPath + "/video/@ref").first?.stringValue)
                let src = try XCTUnwrap(doc.nodes(forXPath: "//asset[@id='" + ref + "']/media-rep/@src").first?.stringValue)
                overlayURL = try XCTUnwrap(URL(string: src))
                XCTAssertTrue(overlayURL.path.hasPrefix(folder.path) || overlayURL.resolvingSymlinksInPath().path.hasPrefix(folder.resolvingSymlinksInPath().path))
                XCTAssertEqual(try doc.nodes(forXPath: "//event/asset-clip[@name='绿幕（原素材）']").count, 1)
                XCTAssertEqual(try doc.nodes(forXPath: "//title[@enabled='0']/text/text-style").first?.stringValue, "带阴影的文字")
            }
            let asset = AVURLAsset(url: overlayURL)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            let track = try XCTUnwrap(tracks.first)
            let audio = try await asset.loadTracks(withMediaType: .audio)
            XCTAssertTrue(audio.isEmpty)
            let (duration, descriptions) = try await track.load(.timeRange, .formatDescriptions)
            XCTAssertEqual(duration.duration.seconds, 0.5, accuracy: 0.0001)
            XCTAssertEqual(descriptions.first.map(CMFormatDescriptionGetMediaSubType), kCMVideoCodecType_AppleProRes4444)
            let reader = try AVAssetReader(asset: asset)
            let frames = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            reader.add(frames)
            XCTAssertTrue(reader.startReading())
            let frame = try XCTUnwrap(frames.copyNextSampleBuffer().flatMap(CMSampleBufferGetImageBuffer))
            CVPixelBufferLockBaseAddress(frame, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
            let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(frame)).assumingMemoryBound(to: UInt8.self)
            let row = CVPixelBufferGetBytesPerRow(frame) * 90
            XCTAssertLessThan(bytes[row + 12 * 4 + 3], 5)
            XCTAssertGreaterThan(bytes[row + 160 * 4 + 3], 250)
            XCTAssertGreaterThan(bytes[row + 160 * 4 + 2], 230)
        }
    }

    func testStandardSpeechCaptionStaysNativeAndFailedPublishCleansItsNewCompanion() async throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        let file = folder.appendingPathComponent("口播.mp4")
        try Data([0]).write(to: file)
        var draft = Draft()
        _ = draft.append(Media(url: file, start: 0, duration: 60_000, canvas: .standard, hasAudio: true))
        let speech = try XCTUnwrap(draft.audioTracks.first?.placements.first)
        let alignment = SpeechAlignment(units: [.init(character: "好", time: 0..<20_000)])
        _ = try draft.addSpeechCaptions(alignment, to: speech)
        let out = folder.appendingPathComponent("剪映")
        try await EditingProjectExport.write(draft, format: .jianying, to: out)
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: out.appendingPathComponent("draft_info.json")))
        let doc = try XCTUnwrap(json as? [String: Any])
        let materials = try XCTUnwrap(doc["materials"] as? [String: [[String: Any]]])
        XCTAssertEqual(materials["texts"]?.first?["type"] as? String, "subtitle")
        XCTAssertEqual(materials["videos"]?.count, 1)
        let tracks = try XCTUnwrap(doc["tracks"] as? [[String: Any]])
        XCTAssertEqual(tracks.first { $0["type"] as? String == "text" }?["attribute"] as? Int, 0)

        let xml = folder.appendingPathComponent("时间线.fcpxml")
        try await EditingProjectExport.write(draft, format: .finalCut, to: xml)
        let contents = try Data(contentsOf: xml)
        let before = Set(try files.contentsOfDirectory(atPath: folder.path))
        do {
            try await EditingProjectExport.write(draft, format: .finalCut, to: xml)
            XCTFail("An existing XML needs explicit replacement")
        } catch {
            XCTAssertEqual(try Data(contentsOf: xml), contents)
            XCTAssertEqual(Set(try files.contentsOfDirectory(atPath: folder.path)), before)
        }
    }

    func testJianyingHardRectangleStaysAnEditableMaskWithoutRendering() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("素材.mov")
        try Data([1]).write(to: file)
        var draft = Draft()
        let id = draft.append(Media(url: file, start: 0, duration: 60_000, canvas: .standard, hasAudio: false))
        XCTAssertTrue(draft.editVideo(id) {
            var mask = VideoMaskSettings(shape: .rectangle)
            mask.setPosition(PicturePosition(x: 96, y: 54))
            $0.mask = mask
        })
        let out = folder.appendingPathComponent("剪映")
        try await EditingProjectExport.write(draft, format: .jianying, to: out)
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: out.appendingPathComponent("draft_info.json")))
        let doc = try XCTUnwrap(json as? [String: Any])
        let materials = try XCTUnwrap(doc["materials"] as? [String: [[String: Any]]])
        let mask = try XCTUnwrap(materials["common_mask"]?.first)
        let config = try XCTUnwrap(mask["config"] as? [String: Any])
        XCTAssertEqual(config["centerX"] as? Double, 0.1)
        XCTAssertEqual(config["centerY"] as? Double, 0.1)
        let tracks = try XCTUnwrap(doc["tracks"] as? [[String: Any]])
        let segment = try XCTUnwrap((tracks.first?["segments"] as? [[String: Any]])?.first)
        XCTAssertTrue(try XCTUnwrap(segment["extra_material_refs"] as? [String]).contains(try XCTUnwrap(mask["id"] as? String)))
    }

    func testSplitAudioLayeringTitlesAndOriginalMediaSurviveBothProjectFormats() async throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        func source(_ prefix: String, audio: Bool) throws -> Media {
            let dir = folder.appendingPathComponent(prefix)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent("同名 & 素材.mp4")
            try Data(prefix.utf8).write(to: url)
            return Media(url: url, start: 0, duration: 120_000, canvas: .standard, hasAudio: audio)
        }
        var draft = Draft()
        let main = draft.append(try source("原音", audio: true))
        let primary = try XCTUnwrap(draft.tracks.first?.id)
        let upper = try XCTUnwrap(draft.insert([try source("AI", audio: false)], at: TimelineDrop(destination: .newTrack(before: primary), position: 60_000)))
        try draft.adoptCodexVideo(upper.id, title: "新镜头", prompt: nil)
        _ = draft.editVideo(upper.id) {
            $0.width.setKey(at: 0, enabled: true)
            $0.width.edit(150, at: 60_000)
            $0.opacity.setKey(at: 0, enabled: true)
            $0.opacity.edit(35, at: 60_000)
        }
        XCTAssertNotNil(draft.split(main, at: 60_000))
        let title = draft.addText(at: 120_000)
        _ = draft.editText(title.id) { $0.content = "<你好> & AI"; $0.opacity = 65 }
        _ = draft.addAIVideoSegment()

        for format: ExportFormat in [.finalCut, .resolve] {
            let url = folder.appendingPathComponent("剪辑" + format.suffix)
            try await EditingProjectExport.write(draft, format: format, to: url)
            let doc = try XMLDocument(contentsOf: url, options: [])
            XCTAssertEqual(try doc.nodes(forXPath: "//resources/asset").count, 2)
            XCTAssertEqual(try doc.nodes(forXPath: "//spine/clip/video").count, 2)
            XCTAssertEqual(try doc.nodes(forXPath: "//clip[@name='新镜头' and @lane='1' and @offset='1/1s']").count, 1)
            XCTAssertEqual(try doc.nodes(forXPath: "//clip[@name='新镜头']/adjust-transform/param[@name='scale']//keyframe[@time='1/1s']/@value").first?.stringValue, "1.5 1.0")
            XCTAssertEqual(try doc.nodes(forXPath: "//clip[@lane='-1' and @duration='2/1s']/audio").count, 1)
            XCTAssertEqual(try doc.nodes(forXPath: "//title/text/text-style").first?.stringValue, "<你好> & AI")
            XCTAssertEqual(try doc.nodes(forXPath: "//title/adjust-blend/@amount").first?.stringValue, "0.65")
            XCTAssertEqual(try doc.nodes(forXPath: "//clip[@name='新镜头']/adjust-blend/param[@name='amount']//keyframe[@time='1/1s']/@value").first?.stringValue, "0.35")
            // A title beginning beyond the end of the primary lane is attached to its trailing gap.
            XCTAssertEqual(try doc.nodes(forXPath: "//spine/gap[@offset='2/1s']/title[@offset='0/1s']").count, 1)
        }
        let dir = folder.appendingPathComponent("剪辑（剪映）", isDirectory: true)
        try await EditingProjectExport.write(draft, format: .jianying, to: dir)
        let info = dir.appendingPathComponent("draft_info.json")
        let data = try Data(contentsOf: info)
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let tracks = try XCTUnwrap(doc["tracks"] as? [[String: Any]])
        XCTAssertEqual(tracks.compactMap { $0["type"] as? String }, ["video", "video", "text", "audio"])
        let upperSegment = try XCTUnwrap((tracks[1]["segments"] as? [[String: Any]])?.first)
        let channels = try XCTUnwrap(upperSegment["common_keyframes"] as? [[String: Any]])
        XCTAssertEqual(channels.compactMap { $0["property_type"] as? String }, ["KFTypeScaleX", "KFTypeAlpha"])
        let keys = try XCTUnwrap(channels.last?["keyframe_list"] as? [[String: Any]])
        XCTAssertEqual((keys[1]["values"] as? [Double])?.first, 0.35)
        let titleSegment = try XCTUnwrap((tracks[2]["segments"] as? [[String: Any]])?.first)
        XCTAssertEqual((titleSegment["clip"] as? [String: Any])?["alpha"] as? Double, 0.65)
        let mats = try XCTUnwrap(doc["materials"] as? [String: [[String: Any]]])
        let video = try XCTUnwrap(mats["videos"]), audio = try XCTUnwrap(mats["audios"])
        let paths = Set((video + audio).compactMap { $0["path"] as? String })
        XCTAssertEqual(paths.count, 2)
        XCTAssertEqual(Set(try paths.map { try String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8) }), ["AI", "原音"])
        let originalPath = try XCTUnwrap(audio.first?["path"] as? String)
        XCTAssertTrue(video.contains { $0["path"] as? String == originalPath })
        do {
            try await EditingProjectExport.write(draft, format: .jianying, to: dir, replacingExisting: true)
            XCTFail("An existing draft folder must never be replaced")
        } catch { XCTAssertEqual(try Data(contentsOf: info), data) }
    }
}

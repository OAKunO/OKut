import AVFoundation
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import OKutCore

final class MediaAndTextTests: XCTestCase {
    func testTimelineFramesAndCoverLoadWhileSeveralAudioLanesRequestWaveforms() async {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent("Tests/Fixtures/timing.mp4")
        let video = Media(url: url, start: 0, duration: 60_000, canvas: .standard, hasAudio: true)
        let framesReady = expectation(description: "Timeline filmstrip and cover are available during audio reads")
        let waveformsReady = expectation(description: "Every requested waveform finishes")
        let work = Task(priority: .utility) {
            await withTaskGroup(of: Bool.self) { group in
                for index in 0..<32 {
                    let audio = Media(url: url, start: Int64(index) * 60_000, duration: 60_000,
                                      canvas: .standard, hasAudio: true, kind: .audio)
                    group.addTask(priority: .utility) { await MediaEngine.waveform(for: audio).hasMeasuredPower }
                }
                let times: [Int64] = [0, 20_000, 40_000]
                var decoded = Set<Int64>()
                for await (time, _) in MediaEngine.timelineFrames(for: video, at: times) { decoded.insert(time) }
                let cover = await MediaEngine.thumbnails(for: video, count: 1)
                XCTAssertEqual(decoded, Set(times))
                XCTAssertEqual(cover.count, 1)
                framesReady.fulfill()
                for await measured in group { XCTAssertTrue(measured) }
                waveformsReady.fulfill()
            }
        }
        defer { work.cancel() }
        await fulfillment(of: [framesReady, waveformsReady], timeout: 15)
    }

    func testMicrophoneWAVFitsAtPlayheadAndReopensAfterMovingProject() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? files.removeItem(at: root) }
        let folder = root.appendingPathComponent("草稿", isDirectory: true)
        let store = DraftStore(url: folder.appendingPathComponent("OKut.json"))
        try files.createDirectory(at: store.microphoneDirectory, withIntermediateDirectories: true)
        let url = store.microphoneDirectory.appendingPathComponent("录音.wav")
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000,
                                                 channels: 1, interleaved: true))
        let tone = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
        tone.frameLength = tone.frameCapacity
        let samples = try XCTUnwrap(tone.int16ChannelData?[0])
        for frame in 0..<Int(tone.frameLength) { samples[frame] = Int16(8000 * sin(Double(frame) * .pi / 50)) }
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
            try file.write(from: tone)
        }
        let audio = try await MediaEngine.inspect(url, expecting: .audio)
        var draft = Draft()
        let original = try XCTUnwrap(draft.addRecording(audio, at: 0))
        let start = draft.frameGrid.frameTicks * 3
        let overdub = try XCTUnwrap(draft.addRecording(audio, at: start))
        XCTAssertEqual(overdub.position, start)
        XCTAssertEqual(draft.audioTracks.map(\.placements), [[original], [overdub]])
        let next = try XCTUnwrap(draft.addRecording(audio, at: original.end))
        XCTAssertEqual(draft.audioTracks.map(\.placements), [[original, next], [overdub]])
        try store.save(draft)

        let moved = root.appendingPathComponent("搬移后的草稿", isDirectory: true)
        try files.moveItem(at: folder, to: moved)
        let movedStore = DraftStore(url: moved.appendingPathComponent("OKut.json"))
        let reopened = try movedStore.load()
        XCTAssertEqual(reopened.audioTracks, draft.audioTracks)
        let movedURL = try XCTUnwrap(reopened.libraryAssets().ordinary.first?.url)
        XCTAssertEqual(movedURL, movedStore.microphoneDirectory.appendingPathComponent("录音.wav"))
        let reopenedAudio = try await MediaEngine.inspect(movedURL, expecting: .audio)
        XCTAssertEqual(reopenedAudio.duration, audio.duration)
    }

    func testUndoCanReuseCompositionForInspectorChangesButRebuildsForTimelineEdits() throws {
        var original = Draft()
        let source = Media(url: URL(fileURLWithPath: "/tmp/preview.mov"), start: 0, duration: 120_000,
                           canvas: .standard, hasAudio: true)
        let video = original.append(source)
        let title = original.addText(at: 0)
        let audio = try XCTUnwrap(original.audioTracks.first?.placements.first?.id)
        var adjusted = original
        adjusted.editVideo(video) { $0.grade[.temperature].edit(30, at: 0) }
        adjusted.editText(title.id) { $0.content = "恢复上一帧" }
        adjusted.editAudio(audio) { $0.volume.edit(0.4, at: 0) }
        XCTAssertTrue(original.sharesPreviewComposition(with: adjusted))

        var split = adjusted
        XCTAssertNotNil(split.split(video, at: 60_000))
        XCTAssertFalse(original.sharesPreviewComposition(with: split))
        var moved = adjusted
        XCTAssertNotNil(moved.move(title.id, to: 60_000))
        XCTAssertFalse(original.sharesPreviewComposition(with: moved))
        var retimed = adjusted
        XCTAssertTrue(retimed.editSpeed(video) { $0.rate.edit(1.5, at: 0) })
        XCTAssertFalse(original.sharesPreviewComposition(with: retimed))
        adjusted.setCustomCanvas(Canvas(width: 640, height: 360, frameTicks: 2500))
        XCTAssertFalse(original.sharesPreviewComposition(with: adjusted))
    }

    func testAdjustableTextEffectsRenderAndPersist() throws {
        let legacy = Data(#"{"content":"粗细 OKut","fontFamily":"","fontSize":64,"shadow":true}"#.utf8)
        var style = try JSONDecoder().decode(TextStyle.self, from: legacy)
        XCTAssertEqual(style.opacity, 100)
        XCTAssertEqual(style.shadowStrength, 100)
        XCTAssertFalse(style.bold)
        let legacyMaximum = Data(#"{"content":"粗细 OKut","fontFamily":"","fontSize":64,"shadow":true,"shadowAmount":300}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(TextStyle.self, from: legacyMaximum).shadowStrength, 100)

        let size = CGSize(width: 640, height: 320)
        let renderer = CIContext()
        func measurements(_ style: TextStyle) throws -> (ink: Int, shadow: Int) {
            let image = try XCTUnwrap(style.appearance.raster(in: size, detail: 1))
            let frame = image.extent.integral
            let width = Int(frame.width), height = Int(frame.height)
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            pixels.withUnsafeMutableBytes { buffer in
                renderer.render(image, toBitmap: buffer.baseAddress!, rowBytes: width * 4,
                                bounds: frame, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            }
            var ink = 0
            var shadow = 0
            for offset in stride(from: 0, to: pixels.count, by: 4) {
                let white = Int(pixels[offset]), alpha = Int(pixels[offset + 3])
                if white >= 192 { ink += 1 }
                shadow += max(0, alpha - white)
            }
            return (ink, shadow)
        }

        let defaultShadow = try measurements(style).shadow
        style.shadowStrength = 85
        XCTAssertGreaterThan(defaultShadow, try measurements(style).shadow)
        style.shadow = false
        let regular = try measurements(style).ink
        style.bold = true
        let medium = try measurements(style).ink
        style.boldStrength = 100
        let heavy = try measurements(style).ink
        XCTAssertGreaterThan(medium, regular)
        XCTAssertGreaterThan(heavy, medium)

        let restored = try JSONDecoder().decode(TextStyle.self, from: JSONEncoder().encode(style))
        XCTAssertEqual(restored, style)
        XCTAssertFalse(restored.shadow)
        XCTAssertEqual(restored.shadowStrength, 85)
        XCTAssertTrue(restored.bold)
        XCTAssertEqual(restored.boldStrength, 100)
    }

    func testTextCenterSnapHoldsAndReleasesEachAxisIndependently() {
        var snap = TextCenterSnap()
        let center = CGSize(width: -34, height: 28)

        XCTAssertEqual(snap.translation(CGSize(width: -29, height: 36), toward: center), CGSize(width: -34, height: 36))
        XCTAssertTrue(snap.x)
        XCTAssertFalse(snap.y)

        XCTAssertEqual(snap.translation(CGSize(width: -44, height: 24), toward: center), center)
        XCTAssertTrue(snap.x && snap.y)

        XCTAssertEqual(snap.translation(CGSize(width: -47, height: 38), toward: center), CGSize(width: -47, height: 28))
        XCTAssertFalse(snap.x)
        XCTAssertTrue(snap.y)

        let outside = CGSize(width: -44, height: 42)
        XCTAssertEqual(snap.translation(outside, toward: center), outside)
        XCTAssertFalse(snap.x || snap.y)
    }

    func testTitlesPreserveIndependentSettingsWhenSplitSavedAndPasted() throws {
        var draft = Draft()
        let title = draft.addText(at: 60_000)
        XCTAssertEqual(draft.tracks.first?.placements.first?.id, title.id)
        XCTAssertTrue(draft.editText(title.id) { style in
            style.content = "第一行\n第二行"
            style.fontFamily = "Helvetica"
            style.fontSize = 48
            style.shadow = true
            style.transform = TextTransform(x: 64, y: -32, scale: 145)
        })
        let tail = try XCTUnwrap(draft.split(title.id, at: 120_000))
        XCTAssertTrue(draft.editText(tail) { $0.content = "另一段" })
        XCTAssertNotNil(draft.trim(tail, edge: .trailing, to: 360_000))

        let document = try JSONEncoder().encode(draft)
        var reopened = try JSONDecoder().decode(Draft.self, from: document)
        XCTAssertEqual(reopened.placements.first?.clip.textStyle?.content, "第一行\n第二行")
        XCTAssertTrue(reopened.placements.last?.clip.textStyle?.shadow == true)
        XCTAssertEqual(reopened.duration, 360_000)
        XCTAssertNil(reopened.media.first?.url)
        let copy = try XCTUnwrap(reopened.copyClips([tail]))
        let paste = try XCTUnwrap(reopened.paste(copy, at: 360_000).first)
        XCTAssertEqual(paste.clip.textStyle?.content, "另一段")
        XCTAssertEqual(paste.clip.textStyle?.fontFamily, "Helvetica")
        XCTAssertEqual(paste.clip.textStyle?.fontSize, 48)
        XCTAssertEqual(paste.clip.textStyle?.transform, TextTransform(x: 64, y: -32, scale: 145))
    }

    func testTextAndVideoRejectEachOthersTracksAndCanCreateSeparateTracks() throws {
        var draft = Draft()
        let video = Media(url: nil, start: 0, duration: 120_000, canvas: .standard, hasAudio: false)
        let videoID = draft.append(video)
        let title = draft.addText(at: 0)
        let titleMedia = try XCTUnwrap(draft.media.first { $0.id == title.clip.mediaID })
        let textTrack = try XCTUnwrap(draft.track(for: title.id))
        let primary = try XCTUnwrap(draft.track(for: videoID))
        XCTAssertEqual(draft.tracks.map(\.kind), [.text, .video])

        let ontoVideo = TimelineDrop(destination: .track(primary.id), position: 240_000)
        let ontoText = TimelineDrop(destination: .track(textTrack.id), position: 240_000)
        XCTAssertNil(draft.movePlacement(for: title.id, to: ontoVideo))
        XCTAssertNil(draft.move(videoID, to: ontoText))
        XCTAssertNil(draft.insert([video], at: ontoText))
        XCTAssertNil(draft.insert([titleMedia], at: ontoVideo))

        let gap = TimelineDrop(destination: .newTrack(before: nil), position: 240_000)
        XCTAssertEqual(draft.move(title.id, to: gap)?.position, 240_000)
        XCTAssertEqual(draft.tracks.map(\.kind), [.video, .text])
        XCTAssertEqual(draft.track(for: videoID)?.id, primary.id)
        XCTAssertNotEqual(draft.track(for: title.id)?.id, textTrack.id)
        let pasted = try XCTUnwrap(draft.copyClips([title.id]))
        let copy = try XCTUnwrap(draft.paste(pasted, at: 480_000).first)
        XCTAssertEqual(draft.track(for: copy.id)?.id, draft.track(for: title.id)?.id)
        let currentText = try XCTUnwrap(draft.track(for: title.id))
        let aboveText = TimelineDrop(destination: .newTrack(before: currentText.id), position: 0)
        XCTAssertNotNil(draft.insert([video], at: aboveText))
        XCTAssertNotNil(draft.insert([video], at: TimelineDrop(destination: .newTrack(before: nil), position: 0)))
        XCTAssertEqual(draft.tracks.map(\.kind), [.video, .video, .text, .video])
        let reopened = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        XCTAssertEqual(reopened.tracks, draft.tracks)
    }

    func testPasteKeepsTextBelowVideoAcrossDrafts() throws {
        var draft = Draft()
        let videoID = draft.append(Media(url: nil, start: 0, duration: 360_000, canvas: .standard, hasAudio: false))
        let title = draft.addText(at: 0)
        let drop = TimelineDrop(destination: .newTrack(before: nil), position: 60_000)
        XCTAssertNotNil(draft.move(title.id, to: drop))

        let clipboard = try XCTUnwrap(draft.copyClips([videoID, title.id]))
        var target = Draft()
        let pasted = target.paste(clipboard, at: 0)
        XCTAssertEqual(target.tracks.map(\.kind), [.video, .text])
        XCTAssertEqual(pasted.map(\.position), [0, 60_000])
    }

    func testLegacyMixedDraftAndClipboardSeparateTitlesWithoutMovingClipsInTime() throws {
        var draft = Draft()
        let videoID = draft.append(Media(url: nil, start: 0, duration: 120_000, canvas: .standard, hasAudio: false))
        let originalPrimary = try XCTUnwrap(draft.track(for: videoID))
        let top = TimelineDrop(destination: .newTrack(before: originalPrimary.id), position: 0)
        let overlay = try XCTUnwrap(draft.insert([Media(url: nil, start: 0, duration: 120_000, canvas: .standard, hasAudio: false)], at: top))
        let title = draft.addText(at: 180_000)
        XCTAssertTrue(draft.editText(title.id) { $0.content = "已有标题" })

        let data = try JSONEncoder().encode(draft)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let lanes = try XCTUnwrap(legacy["tracks"] as? [[String: Any]])
        var mixed = lanes[2]
        mixed["placements"] = try XCTUnwrap(lanes[2]["placements"] as? [[String: Any]])
            + XCTUnwrap(lanes[0]["placements"] as? [[String: Any]])
        legacy["tracks"] = [lanes[1], mixed]

        let legacyData = try JSONSerialization.data(withJSONObject: legacy)
        let reopened = try JSONDecoder().decode(Draft.self, from: legacyData)
        XCTAssertEqual(reopened.tracks.map(\.kind), [.video, .text, .video])
        XCTAssertEqual(reopened.tracks[0].placements.first?.id, overlay.id)
        XCTAssertEqual(reopened.track(for: videoID), originalPrimary)
        let restored = try XCTUnwrap(reopened.track(for: title.id)?.placements.first)
        XCTAssertEqual(restored.position, title.position)
        XCTAssertEqual(restored.clip.duration, title.clip.duration)
        XCTAssertEqual(restored.clip.textStyle?.content, "已有标题")

        legacy["tracks"] = [mixed]
        let clipboardData = try JSONSerialization.data(withJSONObject: legacy)
        let clipboard = try JSONDecoder().decode(TimelineClipboard.self, from: clipboardData)
        var target = Draft()
        let pasted = target.paste(clipboard, at: 60_000)
        XCTAssertEqual(pasted.map(\.position).sorted(), [60_000, 240_000])
        XCTAssertEqual(target.tracks.map(\.kind), [.text, .video])
    }

    func testOldTitleBoundsAndOppositeResizeAnchor() throws {
        let legacy = Data(#"{"content":"OKut 中文","fontFamily":"Helvetica","fontSize":28,"shadow":false}"#.utf8)
        var style = try JSONDecoder().decode(TextStyle.self, from: legacy)
        let canvas = CGSize(width: 320, height: 180)
        let original = try XCTUnwrap(style.bounds(in: canvas))
        XCTAssertEqual(style.transform, TextTransform())
        XCTAssertLessThan(original.width, canvas.width / 2)

        style.transform = style.transform.translated(by: CGSize(width: 17, height: 25))
        let moved = try XCTUnwrap(style.bounds(in: canvas))
        XCTAssertEqual(moved.minX, original.minX + 17, accuracy: 0.01)
        XCTAssertEqual(moved.minY, original.minY + 25, accuracy: 0.01)

        let anchor = CGPoint(x: moved.minX, y: moved.minY)
        style.transform = style.transform.resized(by: 1.5, from: anchor, in: canvas)
        let scaled = try XCTUnwrap(style.bounds(in: canvas))
        XCTAssertEqual(scaled.minX, anchor.x, accuracy: 0.01)
        XCTAssertEqual(scaled.minY, anchor.y, accuracy: 0.01)
        XCTAssertEqual(scaled.width, moved.width * 1.5, accuracy: 0.01)
        XCTAssertEqual(scaled.height, moved.height * 1.5, accuracy: 0.01)
    }

    @MainActor func testExportPreservesAFileCreatedAfterChoosingAnUnusedName() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var draft = Draft()
        draft.setCustomCanvas(Canvas(width: 320, height: 180, frameTicks: 2000))
        let clip = draft.addText(at: 0)
        _ = draft.trim(clip.id, edge: .trailing, to: 6000)
        let exporter = try MediaEngine.makeExporter(try await MediaEngine.render(draft))
        let destination = folder.appendingPathComponent("export.mp4")
        let existing = Data("existing video".utf8)
        try existing.write(to: destination)
        do {
            try await MediaEngine.export(exporter, to: destination, replacingExisting: false)
            XCTFail("An unconfirmed overwrite must fail")
        } catch {
            XCTAssertEqual(try Data(contentsOf: destination), existing)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["export.mp4"])
    }

    @MainActor func testExplicitMP4CodecsHonorCanvasAndFrameRate() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        for frameTicks: Int64 in [2000, 1001, 500] {
            var draft = Draft()
            let canvas = Canvas(width: 320, height: 180, frameTicks: frameTicks)
            draft.setCustomCanvas(canvas)
            let title = draft.addText(at: 0)
            XCTAssertNotNil(draft.trim(title.id, edge: .trailing, to: frameTicks * 24))
            let video = try await MediaEngine.render(draft)
            for codec in VideoExportCodec.allCases {
                let target = folder.appendingPathComponent("output.mp4")
                try await MediaEngine.export(MediaEngine.makeExporter(video, codec: codec), to: target)
                let asset = AVURLAsset(url: target)
                let tracks = try await asset.loadTracks(withMediaType: .video)
                let track = try XCTUnwrap(tracks.first)
                let (descriptions, size, rate) = try await track.load(.formatDescriptions, .naturalSize, .nominalFrameRate)
                let format = try XCTUnwrap(descriptions.first)
                XCTAssertEqual(CMFormatDescriptionGetMediaSubType(format), codec == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC)
                XCTAssertEqual(size, CGSize(width: 320, height: 180))
                XCTAssertEqual(Double(rate), canvas.frameRate, accuracy: 0.02, codec.rawValue)
            }
        }
    }

    @MainActor func test4KCaptionUpdatesOnPausedPlayerItem() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        let blue = CIImage(color: CIColor(red: 0, green: 0, blue: 1)).cropped(to: CGRect(x: 0, y: 0, width: 32, height: 18))
        try CIContext().writePNGRepresentation(of: blue, to: url, format: .RGBA8,
                                              colorSpace: CGColorSpaceCreateDeviceRGB())
        let media = try await MediaEngine.inspect(url)
        var draft = Draft()
        _ = draft.append(media)
        let title = draft.addText(at: 60_000)
        draft.setCustomCanvas(Canvas(width: 3840, height: 2160, frameTicks: 1001))
        let preview = try await MediaEngine.preparePreview(draft)
        // Read the actual paused player output, including its video color management.
        let player = AVPlayer(playerItem: preview.item)
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        preview.item.add(output)
        let renderer = CIContext()
        func frame(at time: CMTime) async throws -> CGImage {
            let reached = await player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
            XCTAssertTrue(reached)
            for _ in 0..<200 {
                if let pixel = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) {
                    let frame = CIImage(cvPixelBuffer: pixel)
                    return try XCTUnwrap(renderer.createCGImage(frame, from: frame.extent))
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("Paused player did not deliver a frame")
            throw CocoaError(.coderValueNotFound)
        }
        let first = try await frame(at: EditTime.cm(90_090))
        XCTAssertGreaterThan(brightPixels(in: first), 20)
        XCTAssertTrue(draft.editText(title.id) { $0.content = "" })
        let refreshed = await preview.refreshPicture(from: draft)
        XCTAssertTrue(refreshed)
        let edited = try await frame(at: EditTime.cm(91_091))
        XCTAssertEqual(brightPixels(in: edited), 0)
        XCTAssertEqual(preview.item.videoComposition?.renderScale, 0.5)
        XCTAssertEqual(player.rate, 0)
    }

    @MainActor func testExtendingTitleReusesMediaAndUpdatesExactPreviewFrames() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        let blue = CIImage(color: .blue).cropped(to: CGRect(x: 0, y: 0, width: 32, height: 18))
        try CIContext().writePNGRepresentation(of: blue, to: url, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        var draft = Draft()
        let base = draft.append(try await MediaEngine.inspect(url))
        draft.setCustomCanvas(Canvas(width: 320, height: 180, frameTicks: 2000))
        let title = draft.addText(at: 60_000)
        XCTAssertNotNil(draft.trim(title.id, edge: .trailing, to: 120_000))
        let original = draft
        let preview = try await MediaEngine.preparePreview(draft)
        func frameInk(_ item: AVPlayerItem, at time: Int64) async throws -> Int {
            let frames = AVAssetImageGenerator(asset: item.asset)
            frames.videoComposition = item.videoComposition
            frames.requestedTimeToleranceBefore = .zero
            frames.requestedTimeToleranceAfter = .zero
            return brightPixels(in: try await frames.image(at: EditTime.cm(time)).image)
        }
        let before = try await frameInk(preview.item, at: 120_000)
        XCTAssertEqual(before, 0)
        XCTAssertNotNil(draft.trim(title.id, edge: .trailing, to: 180_000))
        XCTAssertTrue(draft.changesOnlyTitleTiming(comparedTo: original))
        let updated = try await preview.retimingTitles(from: draft)
        XCTAssertTrue(updated.item.asset === preview.item.asset)
        let extended = try await frameInk(updated.item, at: 120_000)
        let last = try await frameInk(updated.item, at: 178_000)
        let end = try await frameInk(updated.item, at: 180_000)
        XCTAssertGreaterThan(extended, 0)
        XCTAssertGreaterThan(last, 0)
        XCTAssertEqual(end, 0)
        XCTAssertNotNil(draft.move(base, to: 2000))
        XCTAssertFalse(draft.changesOnlyTitleTiming(comparedTo: original))
    }

    @MainActor func testExportRespectsTrackOrderAndAudioTiming() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let imageURL = folder.appendingPathComponent("Blue.png")
        let imageContext = try XCTUnwrap(CGContext(data: nil, width: 320, height: 180, bitsPerComponent: 8, bytesPerRow: 0,
                                                   space: CGColorSpaceCreateDeviceRGB(),
                                                   bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        imageContext.setFillColor(red: 0.12, green: 0.33, blue: 0.80, alpha: 1)
        imageContext.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
        let writer = try XCTUnwrap(CGImageDestinationCreateWithURL(imageURL as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, try XCTUnwrap(imageContext.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(writer))

        let audioURL = folder.appendingPathComponent("Tone.wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let tone = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 96_000))
        tone.frameLength = tone.frameCapacity
        let samples = try XCTUnwrap(tone.floatChannelData?[0])
        for frame in 0..<Int(tone.frameLength) { samples[frame] = Float(sin(Double(frame) * .pi / 50) * 0.2) }
        do {
            let file = try AVAudioFile(forWriting: audioURL, settings: format.settings)
            try file.write(from: tone)
        }

        let image = try await MediaEngine.inspect(imageURL)
        let audio = try await MediaEngine.inspect(audioURL)
        XCTAssertEqual(image.kind, .image)
        XCTAssertEqual(audio.kind, .audio)
        var draft = Draft()
        let imageID = draft.append(image)
        XCTAssertNotNil(draft.trim(imageID, edge: .trailing, to: 90_000))
        let audioDrop = TimelineDrop(destination: .newTrack(before: nil), position: 0)
        XCTAssertNotNil(draft.insert([audio], at: audioDrop))
        XCTAssertEqual(draft.tracks.count, 1)
        XCTAssertEqual(draft.audioTracks.count, 1)
        let title = draft.addText(at: 30_000)
        XCTAssertNotNil(draft.trim(title.id, edge: .trailing, to: 90_000))
        XCTAssertTrue(draft.editText(title.id) {
            $0.content = "OKut 中文"
            $0.fontFamily = "Helvetica"
            $0.fontSize = 36
            $0.shadow = true
            $0.transform = TextTransform(x: 39, y: 38, scale: 125)
        })
        XCTAssertEqual(draft.duration, 120_000)

        let video = try await MediaEngine.render(draft)
        let exporter = try MediaEngine.makeExporter(video)
        let target = folder.appendingPathComponent("Mix.mp4")
        try await MediaEngine.export(exporter, to: target)
        let asset = AVURLAsset(url: target)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(tracks.count, 1)
        let outputDuration = try await asset.load(.duration).seconds
        XCTAssertEqual(outputDuration, 2, accuracy: 1.0 / 30)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let before = try await generator.image(at: EditTime.cm(12_000)).image
        let during = try await generator.image(at: EditTime.cm(60_000)).image
        let after = try await generator.image(at: EditTime.cm(108_000)).image
        XCTAssertEqual(brightPixels(in: before), 0)
        XCTAssertGreaterThan(brightPixels(in: during), 60)
        let expected = try XCTUnwrap(draft.placements.first { $0.id == title.id }?.clip.textStyle?.bounds(in: CGSize(width: 320, height: 180)))
        let crop = try XCTUnwrap(during.cropping(to: expected.insetBy(dx: -4, dy: -4).integral))
        XCTAssertEqual(brightPixels(in: crop), brightPixels(in: during), accuracy: 10)
        XCTAssertEqual(brightPixels(in: after), 0)
        XCTAssertGreaterThan(bluePixels(in: before), 50_000)
        XCTAssertGreaterThan(bluePixels(in: during), 45_000)
        XCTAssertEqual(bluePixels(in: after), 0)

        // Compound just the caption and the sound. The blue image must still be visible
        // through the transparent movie, including before the caption starts.
        var grouped = draft
        let sound = try XCTUnwrap(grouped.audioTracks.first?.placements.first)
        let plan = try XCTUnwrap(grouped.compoundSelection([title.id, sound.id]))
        let compound = try await MediaEngine.renderCompound(plan.source, to: folder.appendingPathComponent("Compound.mov"))
        XCTAssertTrue(compound.hasAudio)
        let canvasSize = CGSize(width: 320, height: 180)
        let emptyHit = await PreviewForegroundHitArea.load(media: compound, time: 12_000, chroma: nil, mask: nil, canvas: canvasSize)
        XCTAssertNil(emptyHit)
        let captionHit = await PreviewForegroundHitArea.load(media: compound, time: 60_000, chroma: nil, mask: nil, canvas: canvasSize)
        let hit = try XCTUnwrap(captionHit)
        let visible = hit.bounds.applying(CGAffineTransform(scaleX: canvasSize.width, y: canvasSize.height))
        XCTAssertTrue(expected.contains(CGPoint(x: visible.midX, y: visible.midY)))
        XCTAssertFalse(hit.contains(CGPoint(x: 0.05, y: 0.05)))
        let compoundClip = try XCTUnwrap(grouped.replaceWithCompound(plan, rendered: compound))
        XCTAssertEqual(grouped.clipCount, 2)
        let groupedPreview = try await MediaEngine.preparePreview(grouped)
        let groupedFrames = AVAssetImageGenerator(asset: groupedPreview.item.asset)
        groupedFrames.videoComposition = groupedPreview.item.videoComposition
        groupedFrames.requestedTimeToleranceBefore = .zero
        groupedFrames.requestedTimeToleranceAfter = .zero
        let transparent = try await groupedFrames.image(at: EditTime.cm(12_000)).image
        let withTitle = try await groupedFrames.image(at: EditTime.cm(60_000)).image
        XCTAssertGreaterThan(bluePixels(in: transparent), 50_000)
        XCTAssertGreaterThan(bluePixels(in: withTitle), 45_000)
        XCTAssertGreaterThan(brightPixels(in: withTitle), 60)
        let hitCrop = try XCTUnwrap(withTitle.cropping(to: visible.insetBy(dx: -2, dy: -2).integral))
        XCTAssertEqual(brightPixels(in: hitCrop), brightPixels(in: withTitle), accuracy: 10)

        // Check the inspector sign on a real HEVC-alpha compound, through playback and MP4 export.
        for value in [18.0, -18.0] {
            var shifted = grouped
            XCTAssertTrue(shifted.editVideo(compoundClip.id) { settings in
                var position = PicturePosition()
                position.inspectorY = value
                settings.position.edit(position, at: 0)
            })
            let shiftedPreview = try await MediaEngine.preparePreview(shifted)
            let playerFrames = AVAssetImageGenerator(asset: shiftedPreview.item.asset)
            playerFrames.videoComposition = shiftedPreview.item.videoComposition
            let shiftedURL = folder.appendingPathComponent("Shift-\(value).mp4")
            let render = try await MediaEngine.render(shifted)
            try await MediaEngine.export(try MediaEngine.makeExporter(render), to: shiftedURL)
            for frames in [playerFrames, AVAssetImageGenerator(asset: AVURLAsset(url: shiftedURL))] {
                frames.requestedTimeToleranceBefore = .zero
                frames.requestedTimeToleranceAfter = .zero
                let frame = try await frames.image(at: EditTime.cm(60_000)).image
                let region = visible.offsetBy(dx: 0, dy: -value).insetBy(dx: -2, dy: -2).integral
                let crop = try XCTUnwrap(frame.cropping(to: region))
                let inside = brightPixels(in: crop)
                XCTAssertGreaterThan(inside, 60)
                XCTAssertEqual(inside, brightPixels(in: frame), accuracy: 10)
            }
        }

        let source = try await MediaEngine.inspect(target)
        let foreground = Media(url: target, start: source.start, duration: 18_000, canvas: source.canvas, hasAudio: false)
        let textTrack = try XCTUnwrap(draft.track(for: title.id))
        let cover = TimelineDrop(destination: .newTrack(before: textTrack.id), position: 54_000)
        let coveringClip = try XCTUnwrap(draft.insert([foreground], at: cover))
        XCTAssertEqual(draft.tracks.map(\.kind), [.video, .text, .video])
        let placeholder = draft.addAIVideoSegment()
        XCTAssertTrue(draft.fillAIFrames(for: placeholder, from: [coveringClip.id]))
        XCTAssertEqual(draft.tracks.first?.placements.map(\.id), [placeholder])

        let covered = try await MediaEngine.render(draft)
        let coveredURL = folder.appendingPathComponent("Covered.mp4")
        try await MediaEngine.export(MediaEngine.makeExporter(covered), to: coveredURL)
        let coveredFrames = AVAssetImageGenerator(asset: AVURLAsset(url: coveredURL))
        coveredFrames.requestedTimeToleranceBefore = .zero
        coveredFrames.requestedTimeToleranceAfter = .zero
        let hiddenTitle = try await coveredFrames.image(at: EditTime.cm(60_000)).image
        let visibleAgain = try await coveredFrames.image(at: EditTime.cm(78_000)).image
        XCTAssertEqual(brightPixels(in: hiddenTitle), 0)
        XCTAssertGreaterThan(bluePixels(in: hiddenTitle), 50_000)
        XCTAssertGreaterThan(brightPixels(in: visibleAgain), 60)

        let preview = try await MediaEngine.preparePreview(draft)
        XCTAssertTrue(draft.editVideo(coveringClip.id) { $0.mask = VideoMaskSettings(shape: .linear) })
        XCTAssertTrue(preview.updatePicture(from: draft))
        let previewFrames = AVAssetImageGenerator(asset: preview.item.asset)
        previewFrames.videoComposition = try XCTUnwrap(preview.item.videoComposition)
        previewFrames.requestedTimeToleranceBefore = .zero
        previewFrames.requestedTimeToleranceAfter = .zero
        let previewTitle = try await previewFrames.image(at: EditTime.cm(60_000)).image
        XCTAssertGreaterThan(brightPixels(in: previewTitle), 60)

        XCTAssertGreaterThan(bluePixels(in: previewTitle), 45_000)
        let textRegion = expected.insetBy(dx: -4, dy: -4).integral
        let liveCrop = try XCTUnwrap(previewTitle.cropping(to: textRegion))
        XCTAssertEqual(brightPixels(in: liveCrop), brightPixels(in: previewTitle), accuracy: 10)

        let maskedURL = folder.appendingPathComponent("Masked.mp4")
        let masked = try await MediaEngine.render(draft)
        try await MediaEngine.export(MediaEngine.makeExporter(masked), to: maskedURL)
        let maskedFrames = AVAssetImageGenerator(asset: AVURLAsset(url: maskedURL))
        maskedFrames.requestedTimeToleranceBefore = .zero
        maskedFrames.requestedTimeToleranceAfter = .zero
        let revealedTitle = try await maskedFrames.image(at: EditTime.cm(60_000)).image
        XCTAssertGreaterThan(brightPixels(in: revealedTitle), 60)
        XCTAssertGreaterThan(bluePixels(in: revealedTitle), 45_000)

        // The same mask exposes lower footage on a normal overlay, but reveals the
        // black canvas of a full AI picture on both preview and export.
        _ = try draft.installAIVideo(foreground, for: placeholder, mode: .picture)
        XCTAssertTrue(draft.editVideo(placeholder) { $0.mask = VideoMaskSettings(shape: .linear) })
        let fullPreview = try await MediaEngine.preparePreview(draft)
        let fullFrames = AVAssetImageGenerator(asset: fullPreview.item.asset)
        fullFrames.videoComposition = try XCTUnwrap(fullPreview.item.videoComposition)
        fullFrames.requestedTimeToleranceBefore = .zero
        fullFrames.requestedTimeToleranceAfter = .zero
        let directPreview = try await fullFrames.image(at: EditTime.cm(60_000)).image
        let fullURL = folder.appendingPathComponent("FullPicture.mp4")
        let fullRender = try await MediaEngine.render(draft)
        // The covered movie stays available to the realtime decoder while only
        // the full picture is drawn. Export can omit the covered source entirely.
        let coveredTime = EditTime.cm(60_000)
        let playbackInstruction = try XCTUnwrap(fullFrames.videoComposition?.instructions.first { $0.timeRange.containsTime(coveredTime) })
        let exportInstruction = try XCTUnwrap(fullRender.videoComposition.instructions.first { $0.timeRange.containsTime(coveredTime) })
        let playbackSources = try XCTUnwrap(playbackInstruction.requiredSourceTrackIDs as? [NSNumber])
        let exportSources = try XCTUnwrap(exportInstruction.requiredSourceTrackIDs as? [NSNumber])
        XCTAssertEqual(exportSources.count, 1)
        XCTAssertEqual(playbackSources.count, 2)
        XCTAssertTrue(Set(exportSources).isSubset(of: Set(playbackSources)))
        try await MediaEngine.export(MediaEngine.makeExporter(fullRender), to: fullURL)
        let fullExport = AVAssetImageGenerator(asset: AVURLAsset(url: fullURL))
        fullExport.requestedTimeToleranceBefore = .zero
        fullExport.requestedTimeToleranceAfter = .zero
        let directExport = try await fullExport.image(at: EditTime.cm(60_000)).image
        for frame in [directPreview, directExport] {
            XCTAssertEqual(brightPixels(in: frame), 0)
            XCTAssertGreaterThan(bluePixels(in: frame), 5_000)
            XCTAssertGreaterThan(countPixels(in: frame) { max($0, $1, $2) < 18 }, 5_000)
        }
        let pastReplacement = try await fullExport.image(at: EditTime.cm(78_000)).image
        XCTAssertGreaterThan(brightPixels(in: pastReplacement), 60)

        // Reuse the existing player item after changing a replacement's opacity.
        XCTAssertTrue(draft.editVideo(placeholder) { $0.opacity = Keyframed(0) })
        XCTAssertTrue(fullPreview.updatePicture(from: draft))
        fullFrames.videoComposition = try XCTUnwrap(fullPreview.item.videoComposition)
        let uncoveredTitle = try await fullFrames.image(at: coveredTime).image
        XCTAssertGreaterThan(brightPixels(in: uncoveredTitle), 60)
        let uncoveredRender = try await MediaEngine.render(draft)
        let instruction = try XCTUnwrap(uncoveredRender.videoComposition.instructions.first { $0.timeRange.containsTime(coveredTime) })
        XCTAssertEqual(instruction.requiredSourceTrackIDs?.count, 2)
    }

    @MainActor func testOpacityMixesLayersAndTitleInPreviewAndExport() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let rect = CGRect(x: 0, y: 0, width: 320, height: 180)
        func solid(_ name: String, _ color: CIColor) async throws -> Media {
            let url = folder.appendingPathComponent(name + ".png")
            try CIContext().writePNGRepresentation(of: CIImage(color: color).cropped(to: rect), to: url,
                                                    format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
            return try await MediaEngine.inspect(url)
        }
        var draft = Draft()
        let base = draft.append(try await solid("base", .blue))
        _ = draft.trim(base, edge: .trailing, to: 90_000)
        let target = TimelineDrop(destination: .newTrack(before: try XCTUnwrap(draft.track(for: base)?.id)), position: 0)
        let red = try await solid("red", .red)
        let overlay = try XCTUnwrap(draft.insert([red], at: target))
        _ = draft.trim(overlay.id, edge: .trailing, to: 90_000)
        let title = draft.addText(at: 0)
        _ = draft.trim(title.id, edge: .trailing, to: 90_000)
        draft.editText(title.id) { $0.content = "OKut"; $0.fontSize = 54; $0.shadow = true }
        let preview = try await MediaEngine.preparePreview(draft)
        draft.editVideo(overlay.id) {
            $0.toggleKeys(for: [.opacity], at: 0)
            $0.opacity.edit(0, at: 60_000)
        }
        draft.editText(title.id) { $0.opacity = 25 }
        XCTAssertTrue(preview.updatePicture(from: draft))
        let frames = AVAssetImageGenerator(asset: preview.item.asset)
        frames.videoComposition = try XCTUnwrap(preview.item.videoComposition)
        let url = folder.appendingPathComponent("Opacity.mp4")
        try await MediaEngine.export(MediaEngine.makeExporter(try await MediaEngine.render(draft)), to: url)
        for generator in [frames, AVAssetImageGenerator(asset: AVURLAsset(url: url))] {
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            let start = try await generator.image(at: .zero).image
            let middle = try await generator.image(at: EditTime.cm(30_000)).image
            let end = try await generator.image(at: EditTime.cm(60_000)).image
            XCTAssertGreaterThan(countPixels(in: start) { $0 > 200 && $1 < 40 && $2 < 40 }, 45_000)
            XCTAssertGreaterThan(countPixels(in: middle) { $0 > 90 && $1 < 40 && $2 > 90 }, 45_000)
            XCTAssertGreaterThan(bluePixels(in: end), 45_000)
            XCTAssertGreaterThan(countPixels(in: end) { $0 > 45 && $1 > 45 && $2 > 180 }, 150)
            XCTAssertEqual(brightPixels(in: end), 0)
        }
        draft.editText(title.id) { $0.opacity = 0 }
        XCTAssertTrue(preview.updatePicture(from: draft))
        frames.videoComposition = try XCTUnwrap(preview.item.videoComposition)
        let hidden = try await frames.image(at: EditTime.cm(60_000)).image
        XCTAssertEqual(bluePixels(in: hidden), hidden.width * hidden.height)
    }

    @MainActor func testClipBlurRefreshesPreviewAndRendersToMP4() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("Stripes.png")
        let width = 320, height = 180
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        for x in stride(from: 0, to: width, by: 4) {
            context.setFillColor(gray: x.isMultiple(of: 8) ? 0 : 1, alpha: 1)
            context.fill(CGRect(x: x, y: 0, width: 4, height: height))
        }
        let writer = try XCTUnwrap(CGImageDestinationCreateWithURL(source as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        var draft = Draft()
        let clip = draft.append(try await MediaEngine.inspect(source))
        let preview = try await MediaEngine.preparePreview(draft)
        XCTAssertTrue(draft.editVideo(clip) {
            $0.toggleKeys(for: [.blur], at: 0)
            $0.blur.edit(100, at: 60_000)
        })
        XCTAssertTrue(preview.updatePicture(from: draft))

        let target = folder.appendingPathComponent("Blurred.mp4")
        try await MediaEngine.export(MediaEngine.makeExporter(try await MediaEngine.render(draft)), to: target)
        let previewFrames = AVAssetImageGenerator(asset: preview.item.asset)
        previewFrames.videoComposition = try XCTUnwrap(preview.item.videoComposition)
        let exportedFrames = AVAssetImageGenerator(asset: AVURLAsset(url: target))
        for generator in [previewFrames, exportedFrames] {
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            let sharp = try await generator.image(at: .zero).image
            let blurred = try await generator.image(at: EditTime.cm(60_000)).image
            XCTAssertGreaterThan(brightPixels(in: sharp), width * height / 3)
            XCTAssertGreaterThan(countPixels(in: blurred) { (65...220).contains(Int($0)) &&
                abs(Int($0) - Int($1)) < 12 && abs(Int($0) - Int($2)) < 12 }, width * height * 3 / 4)
            XCTAssertEqual(blurred.width, sharp.width)
            XCTAssertEqual(blurred.height, sharp.height)
        }
    }

    private func brightPixels(in image: CGImage) -> Int {
        countPixels(in: image) { $0 > 180 && $1 > 180 && $2 > 180 }
    }

    private func bluePixels(in image: CGImage) -> Int {
        countPixels(in: image) { $2 > 130 && $0 < 90 && $1 < 130 }
    }

    private func countPixels(in image: CGImage, matching: (UInt8, UInt8, UInt8) -> Bool) -> Int {
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        return pixels.withUnsafeMutableBufferPointer { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height,
                                          bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return 0 }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return stride(from: 0, to: buffer.count, by: 4).count {
                matching(buffer[$0], buffer[$0 + 1], buffer[$0 + 2])
            }
        }
    }
}

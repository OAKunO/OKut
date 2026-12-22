import AVFoundation
import XCTest
@testable import OKutCore

final class AIVideoGenerationTests: XCTestCase {
    func testWorkerSoundManifestInstallsEachOverlappingCueOnItsOwnTrack() async throws {
        let fm = FileManager.default
        let job = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: job) }
        let stems = job.appendingPathComponent("sound-assets", isDirectory: true)
        try fm.createDirectory(at: stems, withIntermediateDirectories: true)
        let source = stems.appendingPathComponent("点击.wav")
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 1, interleaved: true))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
        buffer.frameLength = buffer.frameCapacity
        try AVAudioFile(forWriting: source, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
            .write(from: buffer)
        try Data(#"[{"frame":1,"file":"点击.wav"},{"frame":2,"file":"点击.wav"}]"#.utf8)
            .write(to: stems.appendingPathComponent("index.json"))

        var draft = Draft()
        let id = draft.addAIVideoSegment()
        try draft.setAIFrameRange(start: 20, end: 49, for: id)
        let brief = try draft.aiVideoBrief(for: id, mode: .picture)
        let pictureURL = job.appendingPathComponent("画面.mp4")
        var picture = Media(url: pictureURL, start: 0, duration: brief.frameCount * brief.frameTicks, canvas: draft.renderCanvas, hasAudio: false)
        let cues = try await AIVideoGeneration.collectSounds(from: job, for: pictureURL, brief: brief)
        XCTAssertEqual(Set(cues.compactMap { $0.asset.url }).count, 2)
        for cue in cues {
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(cue.asset.url)), try Data(contentsOf: source))
        }
        picture.generatedSounds = cues
        _ = try draft.installAIVideo(picture, for: id, mode: .picture)
        let audio = draft.audioTracks.flatMap(\.placements).sorted { $0.position < $1.position }
        XCTAssertEqual(audio.map(\.position), [21, 22].map { $0 * brief.frameTicks })
        XCTAssertEqual(audio.map(\.clip.soundOwnerID), [id, id])
        XCTAssertEqual(draft.audioTracks.filter { !$0.placements.isEmpty }.count, 2)
    }

    func testCodexTaskKeepsTaskVerbatimAndSavesResultSeparatelyFromTimeline() throws {
        var draft = Draft()
        draft.captionManuscript = "仅存在于制作草稿的稿件"
        let id = draft.addAIVideoSegment()
        let task = "  录制本地测试窗口\n保留鼠标  "
        draft.setAIPrompt(task, for: id)
        try draft.setAIFrameRange(start: 10, end: 19, for: id)
        let brief = try draft.aiVideoBrief(for: id, mode: .codexTask)
        XCTAssertEqual(brief.prompt, task)
        XCTAssertEqual(brief.frameCount, 10)
        XCTAssertNil(brief.referenceManuscript)
        XCTAssertTrue(brief.speech.isEmpty)
        let timeline = try XCTUnwrap(draft.placements.first { $0.id == id })
        let result = Media(url: URL(fileURLWithPath: "/tmp/task-result.mp4"), start: 0, duration: 20_000,
                           canvas: draft.renderCanvas, hasAudio: true)
        try draft.saveAICodexTaskVideo(result, for: id, title: "本地演示")
        let restored = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        let placement = try XCTUnwrap(restored.placements.first { $0.id == id })
        XCTAssertEqual(restored.aiMedia(for: id)?.id, timeline.clip.mediaID)
        XCTAssertEqual(placement.position, timeline.position)
        XCTAssertEqual(placement.end, timeline.end)
        XCTAssertEqual(restored.aiCodexTaskOutput(for: id)?.mediaID, result.id)
        XCTAssertEqual(restored.aiCodexTaskOutput(for: id)?.title, "本地演示")
        XCTAssertEqual(restored.media.first { $0.id == result.id }?.hasAudio, true)
    }

    func testListStatusReflectsMissingFieldsActiveJobsAndSavedResults() throws {
        var draft = Draft()
        let id = draft.addAIVideoSegment()
        func status(in draft: Draft, isGenerating: Bool = false, hasFailed: Bool = false) throws -> AIVideoSegment.Status {
            let segment = try XCTUnwrap(draft.aiVideoSegments.first { $0.id == id })
            let media = draft.aiMedia(for: id)
            let status = segment.status(media: media, isGenerating: isGenerating, hasFailed: hasFailed)
            if let media {
                let clip = try XCTUnwrap(draft.placements.first { $0.id == id })
                XCTAssertEqual(draft.aiVideoStatus(for: clip, media: media, isGenerating: isGenerating, hasFailed: hasFailed), status)
            }
            return status
        }

        XCTAssertEqual(try status(in: draft), .incomplete)
        draft.setAIPrompt("黑白线稿", for: id)
        try draft.setAIFrame(0, at: .start, for: id)
        XCTAssertEqual(try status(in: draft), .incomplete)
        try draft.setAIFrame(29, at: .end, for: id)
        XCTAssertEqual(try status(in: draft), .ready)
        XCTAssertEqual(try status(in: draft, hasFailed: true), .failed)
        XCTAssertEqual(try status(in: draft, isGenerating: true, hasFailed: true), .generating)
        draft.setAIPrompt(" \n ", for: id)
        XCTAssertEqual(try status(in: draft), .incomplete)
        draft.setAIPrompt("黑白线稿", for: id)
        XCTAssertEqual(try status(in: draft, isGenerating: true), .generating)
        XCTAssertEqual(try status(in: draft), .ready)

        let video = Media(url: URL(fileURLWithPath: "/tmp/status-result.mp4"), start: 0, duration: 60_000,
                          canvas: .standard, hasAudio: false)
        _ = try draft.installAIVideo(video, for: id, mode: .picture)
        let restored = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        XCTAssertEqual(try status(in: restored), .completed)
        XCTAssertEqual(try status(in: restored, hasFailed: true), .failed)
        XCTAssertEqual(try status(in: restored, isGenerating: true), .generating)

        try draft.setAIFrame(28, at: .end, for: id)
        XCTAssertEqual(try status(in: draft), .ready)
    }

    func testBriefContainsOnlySpokenUnitsInWindowOnSegmentClock() throws {
        var draft = Draft()
        let asset = Media(url: URL(fileURLWithPath: "/private/test/name.mov"), start: 0, duration: 120_000,
                          canvas: .standard, hasAudio: true)
        _ = draft.append(asset)
        let audio = try XCTUnwrap(draft.audioTracks.first?.placements.first)
        var session = SpeechCutSession(source: try XCTUnwrap(draft.speechCutSource(for: audio.id)))
        session.manuscript = "原口播稿"
        draft.speechCut = session
        draft.captionManuscript = "另一份文稿"
        _ = try draft.addSpeechCaptions(.init(units: [
            .init(character: "前", time: 0..<5_000),
            .init(character: "甲", time: 28_000..<42_000),
            .init(character: "乙", time: 51_000..<64_000),
            .init(character: "后", time: 80_000..<100_000)
        ]), to: audio)
        let id = draft.addAIVideoSegment()
        draft.setAIPrompt("黑白线稿", for: id)
        try draft.setAIFrame(15, at: .start, for: id)
        try draft.setAIFrame(29, at: .end, for: id)
        let brief = try draft.aiVideoBrief(for: id, mode: .greenScreen)
        XCTAssertEqual(brief.frameCount, 15)
        XCTAssertEqual(brief.referenceManuscript, "原口播稿")
        XCTAssertEqual(brief.prompt, "黑白线稿")
        XCTAssertEqual(brief.speech.map(\.text), ["甲", "乙"])
        XCTAssertEqual(brief.speech.map(\.startSeconds), [0, 0.35])
        XCTAssertEqual(brief.speech.map(\.endSeconds), [0.2, 0.5])
        let json = String(decoding: try JSONEncoder().encode(brief), as: UTF8.self)
        XCTAssertFalse(json.contains("name.mov"))
        XCTAssertFalse(json.contains("另一份文稿"))
        XCTAssertFalse(json.contains("前"))
    }

    func testSlicingCaptionKeepsOnlyTheSpokenTextOfItsLastRetainedUnit() throws {
        let timing = CaptionTiming(text: "AI天气", audioMediaID: nil, audioClipID: nil,
                                   estimated: true, units: [
                                    .init(characterOffset: 0, spoken: nil, sourceStart: 0, sourceEnd: 40, start: 0, end: 40),
                                    .init(characterOffset: 2, spoken: nil, sourceStart: 40, sourceEnd: 60, start: 40, end: 60),
                                    .init(characterOffset: 3, spoken: nil, sourceStart: 60, sourceEnd: 80, start: 60, end: 80)
                                   ])
        let kept = try XCTUnwrap(timing.sliced(to: 0..<40, audioClips: [:]))
        XCTAssertEqual(kept.units.count, 1)
        XCTAssertEqual(kept.displayText(at: 0, characters: Array(kept.text)), "AI")
    }

    func testMixRecognitionDoesNotRepeatSpeechAcrossCopiesOfTheSameAudio() throws {
        var draft = Draft()
        let asset = Media(url: nil, start: 0, duration: 60_000, canvas: .standard, hasAudio: true)
        _ = draft.append(asset)
        _ = draft.append(asset)
        var session = SpeechCutSession(input: .timeline(draft.speechCutTimeline))
        session.phrases = [.init(glyphs: [.init(id: 1, text: "我", prefix: "", time: 10_000..<20_000)], manuscript: nil)]
        draft.speechCut = session
        let id = draft.addAIVideoSegment()
        try draft.setAIFrame(30, at: .start, for: id)
        try draft.setAIFrame(59, at: .end, for: id)
        XCTAssertTrue(try draft.aiVideoBrief(for: id, mode: .picture).speech.isEmpty)
    }

    func testAnalysisWithoutCaptionsFollowsTrimmedAudioAndPreservesGaps() throws {
        var draft = Draft()
        let asset = Media(url: nil, start: 8_000, duration: 240_000, canvas: .standard, hasAudio: true)
        _ = draft.append(asset)
        let audio = try XCTUnwrap(draft.audioTracks.first?.placements.first)
        var session = SpeechCutSession(source: try XCTUnwrap(draft.speechCutSource(for: audio.id)))
        session.phrases = [.init(glyphs: [
            .init(id: 0, text: "前", prefix: "", time: 0..<20_000),
            .init(id: 1, text: "中", prefix: "", time: 80_000..<100_000)
        ], manuscript: nil)]
        draft.speechCut = session
        XCTAssertNotNil(draft.trim(audio.id, edge: .leading, to: 60_000))
        XCTAssertNotNil(draft.move(audio.id, to: 0))
        let id = draft.addAIVideoSegment()
        try draft.setAIFrame(0, at: .start, for: id)
        try draft.setAIFrame(29, at: .end, for: id)
        let brief = try draft.aiVideoBrief(for: id, mode: .picture)
        XCTAssertEqual(brief.speech.map(\.text), ["中"])
        XCTAssertEqual(brief.speech.first?.startSeconds, EditTime.seconds(20_000))
        XCTAssertEqual(brief.speech.first?.endSeconds, EditTime.seconds(40_000))
    }

    func testRegenerationReferencesUnderlyingFootageAndPreservesTargetSpan() throws {
        var draft = Draft()
        let film = Media(url: URL(fileURLWithPath: "/tmp/source.mov"), start: 0, duration: 60_000,
                         canvas: .standard, hasAudio: true)
        let cameraID = draft.append(film)
        let id = draft.addAIVideoSegment()
        XCTAssertTrue(draft.fillAIFrames(for: id, from: [cameraID]))
        var video = Media(url: URL(fileURLWithPath: "/tmp/first-drawing.mov"), start: 0, duration: 60_000,
                          canvas: .standard, hasAudio: false)
        let sound = Media(url: URL(fileURLWithPath: "/tmp/click.wav"), start: 0, duration: 10_000,
                          canvas: .standard, hasAudio: true, kind: .audio)
        video.generatedSounds = [GeneratedSoundCue(offsetTicks: 2000, asset: sound), GeneratedSoundCue(offsetTicks: 4000, asset: sound)]
        _ = try draft.installAIVideo(video, for: id, mode: .picture)
        let installed = try draft.installAIVideo(video, for: id, mode: .picture)
        XCTAssertFalse(installed.hasAudio)
        let clips = draft.audioTracks.flatMap(\.placements).filter { $0.clip.soundOwnerID == id }
        XCTAssertEqual(clips.map(\.position), [2000, 4000])
        XCTAssertEqual(draft.audioTracks.count, 3)
        XCTAssertEqual(Set(clips.map(\.id)).count, 2)
        let reference = draft.aiReference(in: 0..<60_000, hiding: id)
        XCTAssertEqual(reference.duration, draft.duration)
        XCTAssertFalse(reference.audioTracks.flatMap(\.placements).contains { $0.clip.soundOwnerID == id })
        XCTAssertEqual(reference.track(for: cameraID), draft.track(for: cameraID))
        XCTAssertFalse(reference.clips.contains { $0.mediaID == installed.id })
        XCTAssertFalse(reference.playbackAudioTracks.flatMap(\.placements).contains { $0.id == id })
        XCTAssertEqual(draft.aiMedia(for: id)?.aiVideoMode, .picture)
    }

    func testReplaceOnlyTargetAndRestorePromptAcrossEditingAndReopen() throws {
        var draft = Draft()
        let id = draft.addAIVideoSegment()
        draft.setAIPrompt("手绘", for: id)
        try draft.setAIFrame(10, at: .start, for: id)
        try draft.setAIFrame(29, at: .end, for: id)
        let copy = try XCTUnwrap(draft.paste(try XCTUnwrap(draft.copyClips([id])), at: 100_000).first)
        let video = Media(url: URL(fileURLWithPath: "/tmp/generated.mp4"), start: 0, duration: 40_000,
                          canvas: .standard, hasAudio: false)
        let first = try draft.installAIVideo(video, for: id, mode: .greenScreen)
        XCTAssertEqual(first.fileName, "AI片段一")
        XCTAssertEqual(first.aiVideoMode, .greenScreen)
        XCTAssertEqual(draft.aiMedia(for: copy.id)?.kind, .aiPlaceholder)
        XCTAssertEqual(draft.clips.first { $0.id == id }?.videoAdjustments?.chromaKey?.enabled, true)
        _ = try draft.installAIVideo(video, for: id, mode: .picture)
        let restored = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        XCTAssertNil(restored.clips.first { $0.id == id }?.videoAdjustments?.chromaKey)
        XCTAssertEqual(restored.aiMedia(for: id)?.url, video.url)
        XCTAssertEqual(restored.aiMedia(for: id)?.aiVideoMode, .picture)
        XCTAssertEqual(restored.aiVideoSegments.first { $0.id == id }?.prompt, "手绘")
        try draft.setAIFrame(28, at: .end, for: id)
        XCTAssertEqual(draft.aiMedia(for: id)?.kind, .aiPlaceholder)
        XCTAssertEqual(draft.aiMedia(for: copy.id)?.kind, .aiPlaceholder)
    }
}

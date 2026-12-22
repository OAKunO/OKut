import XCTest
@testable import OKutCore

final class SpeechCutTests: XCTestCase {
    private let media = Media(url: URL(fileURLWithPath: "/tmp/speech-cut.mov"), start: 8_000,
                              duration: 180_000, canvas: .standard, hasAudio: true)
    private let speech = SpeechAlignment(units: [
        .init(character: "我", time: 8_200..<11_600), .init(character: "说", time: 13_100..<17_500),
        .init(character: "嗯", time: 18_200..<20_900), .init(character: "，", time: nil),
        .init(character: "A", time: 28_700..<34_000), .init(character: "I", time: 35_200..<38_800)
    ])

    func testTraditionalGridSelectionSurvivesRerecognitionAndGeneratesSimplifiedSubtitles() throws {
        var draft = Draft()
        let id = draft.append(media)
        var session = SpeechCutSession(source: try XCTUnwrap(draft.speechCutSource(for: id)))
        let first: Range<Int64> = 6_000..<12_000
        let second: Range<Int64> = 12_000..<18_000
        let old = SpeechCutPhrase(glyphs: [.init(id: 0, text: "畫", prefix: "", time: first),
                                          .init(id: 1, text: "質", prefix: "", time: second)], manuscript: nil)
        session.phrases = [old]
        session.recognizedVocabulary = ""
        session.selected = [0, 1]
        _ = try draft.updateSpeechCutCaptions(session)
        XCTAssertEqual(draft.tracks[0].placements.first?.clip.textStyle?.content, "画质")

        try session.receive(.init(units: [.init(character: "畫", time: first), .init(character: "質", time: second)]))
        XCTAssertEqual(session.phrases.flatMap(\.glyphs).map(\.text), ["画", "质"])
        XCTAssertEqual(session.selected, [0, 1])
        XCTAssertEqual(session.spans(grid: draft.frameGrid).map(\.range), [6_000..<18_000])
        _ = try draft.applySpeechCut(session)
        XCTAssertEqual(draft.tracks[0].placements.first?.clip.textStyle?.content, "画质")
    }

    func testResizingCanvasKeepsAppliedCutResumableAndMatchesFreshPresets() throws {
        var draft = Draft()
        let id = draft.append(media)
        let audio = try XCTUnwrap(draft.speechCutSource(for: id)).audio.placement
        _ = try draft.addSpeechCaptions(speech, to: audio)
        let manual = draft.addText(at: 0)
        var session = try draft.chatSpeechCut(for: [])
        try session.receive(speech)
        session.selected = [0, 1, 3, 4]
        _ = try draft.applySpeechCut(session)
        let ids = try XCTUnwrap(draft.speechCut?.generatedCaptionIDs)
        XCTAssertFalse(ids.isEmpty)
        for canvas in [Canvas(width: 3840, height: 2160, frameTicks: 2000),
                       Canvas(width: 1280, height: 720, frameTicks: 2000), .standard] {
            draft.setCustomCanvas(canvas)
            let saved = try XCTUnwrap(draft.speechCut)
            XCTAssertTrue(draft.canResumeSpeechCut(saved))
            let preset = TextStyle.speechCaptionPreset(for: canvas)
            for item in draft.placements where ids.contains(item.id) {
                XCTAssertEqual(item.clip.textStyle?.fontSize, preset.fontSize)
                XCTAssertEqual(item.clip.textStyle?.transform, preset.transform)
            }
            guard case .timeline(let original) = saved.source else { return XCTFail("Expected timeline mix") }
            let titles = original.tracks.flatMap(\.placements)
            XCTAssertEqual(titles.first { $0.id == manual.id }?.clip.textStyle, manual.clip.textStyle)
            XCTAssertEqual(titles.first { $0.clip.textStyle?.isSpeechCaption == true }?.clip.textStyle?.fontSize, preset.fontSize)
        }
    }

    func testWhisperHintsOnlyReuseTheApplicableGrid() throws {
        var draft = Draft()
        let id = draft.append(media)
        var session = SpeechCutSession(source: try XCTUnwrap(draft.speechCutSource(for: id)))
        session.manuscript = "我在26级用了[NoteKit](https://example.invalid)，后来又在说notekit，累计三十七万字。I am quite happy today."
        XCTAssertEqual(session.referenceTerms, "26级、NoteKit、三十七万")
        try session.receive(speech)
        XCTAssertTrue(session.reusableForManuscript)
        XCTAssertNil(session.recognizedReferenceTerms)

        try session.receive(speech, referenceTerms: session.referenceTerms)
        session.manuscript = "这是另外一次表述。26级，NoteKit，三十七万。"
        XCTAssertTrue(session.reusableForManuscript)
        session.manuscript = "这次说的是一个WordBook。"
        XCTAssertFalse(session.reusableForManuscript)
        XCTAssertTrue(session.currentRecognition)
        try session.receive(speech)
        XCTAssertTrue(session.reusableForManuscript)
        session.vocabulary = "新的手工词"
        XCTAssertFalse(session.reusableForManuscript)
    }

    func testDisjointSelectionsCutLinkedMediaAndPlaceEditableSubtitlesOnOneTrack() throws {
        var draft = Draft()
        draft.append(media) // An earlier take of the very same file.
        let videoID = draft.append(media)
        let next = draft.append(media)
        let audioID = try XCTUnwrap(draft.alignedCounterparts(for: [videoID]).first)
        for id in [videoID, audioID] { XCTAssertTrue(draft.editSpeed(id) { $0.rate.edit(2, at: 0) }) }
        XCTAssertTrue(draft.editVideo(videoID) { $0.rotation.edit(12, at: 0) })
        XCTAssertTrue(draft.editAudio(audioID) { $0.volume.edit(0.5, at: 0) })
        let original = try XCTUnwrap(draft.speechCutSource(for: videoID))
        let untouchedVideo = draft.tracks[0].placements.filter { $0.id != videoID }
        let untouchedAudio = draft.audioTracks[0].placements.filter { $0.id != audioID }
        let manual = draft.addText(at: 0)
        _ = try draft.addSpeechCaptions(speech, to: original.audio.placement)
        var session = SpeechCutSession(source: original)
        try session.receive(speech)
        session.selected = [0, 1, 3, 4]
        let first = try draft.applySpeechCut(session)
        XCTAssertEqual(first.position, 180_000)
        XCTAssertEqual(session.keptDuration(grid: draft.frameGrid), 22_000)
        XCTAssertEqual(draft.tracks.first?.placements.compactMap { $0.clip.textStyle?.content }, ["我说", "AI"])
        let audio = draft.audioTracks[0].placements.filter { !untouchedAudio.contains($0) }
        let video = try XCTUnwrap(draft.track(for: next)).placements.filter { !untouchedVideo.contains($0) }
        XCTAssertEqual(audio.map(\.position), [180_000, 190_000])
        XCTAssertEqual(video.map(\.position), audio.map(\.position))
        XCTAssertEqual(audio.map(\.clip.start), [24_000, 64_000])
        XCTAssertEqual(video.map(\.clip.start), audio.map(\.clip.start))
        XCTAssertEqual(audio.map(\.clip.sourceDuration), [20_000, 24_000])
        XCTAssertEqual(draft.alignedCounterparts(for: [audio[1].id]), [video[1].id])
        XCTAssertEqual(audio[1].clip.audio?.level(at: 200), 0.5)
        XCTAssertEqual(video[1].clip.videoAdjustments?.rotation.value(at: 200), 12)
        XCTAssertTrue((untouchedVideo + untouchedAudio + [manual]).allSatisfy(draft.placements.contains))
        let timing = try XCTUnwrap(draft.tracks[0].placements.last?.clip.textStyle?.captionTiming)
        XCTAssertEqual(timing.audioClipID, audio[1].id)
        XCTAssertEqual(timing.units.map(\.sourceStart), [65_400, 78_400])
        XCTAssertEqual(timing.units.map(\.start), [700, 7_200])
        XCTAssertEqual(timing.estimated, true)

        draft = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        var resumed = try XCTUnwrap(draft.speechCut)
        XCTAssertTrue(draft.canResumeSpeechCut(resumed))
        XCTAssertEqual(resumed.selected, session.selected)
        resumed.selected = [2]
        resumed.includeCaptions = false
        _ = try draft.applySpeechCut(resumed)
        XCTAssertEqual(draft.tracks.filter { $0.kind == .text }.flatMap(\.placements), [manual])
        XCTAssertEqual(draft.audioTracks[0].placements.count, 3)
        XCTAssertTrue((untouchedVideo + untouchedAudio + [manual]).allSatisfy(draft.placements.contains))
    }

    func testEmptyStaleAndCollidingCutsLeaveTimelineIntact() throws {
        var draft = Draft()
        let audioID = draft.append(Media(url: media.url, start: 0, duration: 100_000, canvas: .standard,
                                         hasAudio: true, kind: .audio))
        var session = SpeechCutSession(source: try XCTUnwrap(draft.speechCutSource(for: audioID)))
        try session.receive(speech)
        XCTAssertThrowsError(try draft.applySpeechCut(session))
        XCTAssertEqual(draft.clipCount, 1)
        session.selected = [0]
        let first = try draft.applySpeechCut(session)
        session = try XCTUnwrap(draft.speechCut)
        let other = draft.append(Media(url: media.url, start: 0, duration: 20_000, canvas: .standard,
                                       hasAudio: true, kind: .audio))
        session.selected = [0, 1, 2, 3, 4]
        let before = draft.placements
        XCTAssertThrowsError(try draft.applySpeechCut(session))
        XCTAssertEqual(draft.placements, before)
        draft.remove(other)
        XCTAssertTrue(draft.editAudio(first.id) { $0.volume.edit(0.25, at: 0) })
        XCTAssertFalse(draft.canResumeSpeechCut(session))
        let edited = draft.placements
        XCTAssertThrowsError(try draft.applySpeechCut(session))
        XCTAssertEqual(draft.placements, edited)
    }

    func testSubframeSelectionsUseOneVideoFrameAndRetainDecimalAndSpaces() throws {
        var draft = Draft()
        let id = draft.append(media)
        var session = SpeechCutSession(source: try XCTUnwrap(draft.speechCutSource(for: id)))
        let heard = SpeechAlignment(units: [
            .init(character: "1", time: 100..<220), .init(character: ".", time: nil),
            .init(character: "5", time: 220..<450), .init(character: " ", time: nil),
            .init(character: "A", time: 450..<620), .init(character: "啊", time: 620..<800),
            .init(character: "I", time: 800..<1100)
        ])
        try session.receive(heard)
        session.selected = [0, 1, 2, 4]
        let first = try draft.applySpeechCut(session)
        XCTAssertEqual(first.clip.duration, draft.frameGrid.frameTicks)
        XCTAssertEqual(draft.tracks[0].placements.map { $0.clip.textStyle?.content }, ["1.5 AI"])
        XCTAssertEqual(draft.tracks[0].end, first.end)
    }

    func testSuggestedRangesRemainEditableAndLeaveTimelineUntouched() throws {
        var draft = Draft()
        let id = draft.append(media)
        var session = SpeechCutSession(source: try XCTUnwrap(draft.speechCutSource(for: id)))
        try session.receive(speech)
        session.manuscript = "我说 AI"
        XCTAssertTrue(session.currentRecognition)
        XCTAssertFalse(session.currentManuscript)
        let before = draft.placements
        try session.useSuggestion(.init(keep: [.init(start: 0, end: 1, first: "我", last: "说"),
                                                .init(start: 3, end: 4, first: "A", last: "I")]))
        XCTAssertEqual(session.selected, [0, 1, 3, 4])
        for invalid in [SpeechKeepRange(start: 1, end: 3, first: "说", last: "A"),
                        .init(start: 2, end: 20, first: "嗯", last: "I"),
                        .init(start: 2, end: 3, first: "呃", last: "A")] {
            XCTAssertThrowsError(try session.useSuggestion(.init(keep: [.init(start: 0, end: 1, first: "我", last: "说"), invalid])))
            XCTAssertEqual(session.selected, [0, 1, 3, 4])
        }
        session.selected.remove(0)
        draft.speechCut = session
        let restored = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        XCTAssertEqual(restored.speechCut?.selected, [1, 3, 4])
        XCTAssertEqual(restored.placements, before)
        try session.useSuggestion(.init(keep: []))
        XCTAssertTrue(session.selected.isEmpty)
        session.vocabulary = "新词"
        XCTAssertFalse(session.currentRecognition)
    }

    func testDragExtendsAcrossPhrasesAndRestoresSelectionOnReversal() {
        let starting: Set<Int> = [1, 9, 20]
        let keep = SpeechGlyphRangeSelection(at: 4, selection: starting, extendingFrom: nil)
        XCTAssertEqual(keep.through(12), starting.union(4...12))
        XCTAssertEqual(keep.through(5), [1, 4, 5, 9, 20])
        XCTAssertEqual(keep.through(2), [1, 2, 3, 4, 9, 20])
        let remove = SpeechGlyphRangeSelection(at: 9, selection: starting, extendingFrom: nil)
        XCTAssertEqual(remove.through(1), [20])
        XCTAssertEqual(remove.through(8), [1, 20])
        let shift = SpeechGlyphRangeSelection(at: 12, selection: starting, extendingFrom: 9)
        XCTAssertEqual(shift.through(12), starting.union(9...12))
    }

    func testTimelineMixCutsOverlappingLayersUsingTheSameClockAndCanBeReapplied() throws {
        var draft = Draft()
        draft.append(media)
        let voice = Media(url: URL(fileURLWithPath: "/tmp/voice.wav"), start: 3_000,
                          duration: 90_000, canvas: .standard, hasAudio: true, kind: .audio)
        let voiceClip = try XCTUnwrap(draft.insert([voice], at: .init(destination: .newTrack(before: nil), position: 16_000)))
        let picture = Media(url: URL(fileURLWithPath: "/tmp/cover.png"), start: 0, duration: 30_000,
                            canvas: .standard, hasAudio: false, kind: .image)
        _ = try XCTUnwrap(draft.insert([picture], at: .init(destination: .newTrack(before: draft.tracks[0].id), position: 12_000)))
        let note = draft.addText(at: 30_000)
        XCTAssertTrue(draft.editText(note.id) { $0.content = "旁白标题" })
        let snapshot = draft.speechCutTimeline
        XCTAssertEqual(snapshot.mix, draft.timelineSpeechAudio)
        XCTAssertEqual(snapshot.mix.tracks.count, 2)
        XCTAssertEqual(snapshot.mix.duration, draft.duration)
        let phase = SpeechCutInput.timeline(snapshot)
        var session = SpeechCutSession(input: phase)
        try session.receive(speech)
        session.selected = [0, 1, 3, 4]
        let applied = try draft.applySpeechCut(session)
        XCTAssertEqual(applied.position, 0)
        XCTAssertEqual(draft.duration, 22_000)
        let lanes = draft.tracks
        XCTAssertEqual(lanes[0].placements.map { $0.clip.textStyle?.content }, ["我说", "AI"])
        XCTAssertEqual(lanes[0].placements[1].clip.textStyle?.captionTiming?.units.first?.sourceStart, 28_700)
        let titles = lanes.flatMap(\.placements).filter { $0.clip.textStyle?.content == "旁白标题" }
        XCTAssertEqual(titles.map(\.position), [12_000])
        XCTAssertEqual(titles.map(\.clip.duration), [10_000])
        let photos = lanes.flatMap(\.placements).filter { $0.clip.mediaID == picture.id }
        XCTAssertEqual(photos.map(\.position), [4_000, 10_000])
        XCTAssertEqual(photos.map(\.clip.start), [0, 0])
        let voices = draft.audioTracks.flatMap(\.placements).filter { $0.clip.mediaID == voiceClip.clip.mediaID }
        XCTAssertEqual(voices.map(\.position), [8_000, 10_000])
        XCTAssertEqual(voices.map(\.clip.start), [3_000, 15_000])
        let videoPieces = draft.tracks.first(where: \.isPrimary)!.placements
        XCTAssertEqual(videoPieces.map(\.position), [0, 10_000])
        XCTAssertTrue(videoPieces.allSatisfy { draft.alignedCounterparts(for: [$0.id]).count == 1 })

        draft = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        var restored = try XCTUnwrap(draft.speechCut)
        XCTAssertTrue(draft.canResumeSpeechCut(restored))
        restored.selected = [0]
        restored.includeCaptions = false
        _ = try draft.applySpeechCut(restored)
        XCTAssertEqual(draft.duration, 4_000)
        XCTAssertEqual(draft.placements.count, 2)
        restored = try XCTUnwrap(draft.speechCut)
        restored.selected = [3, 4]
        _ = try draft.applySpeechCut(restored)
        XCTAssertTrue(draft.media.contains { $0.id == note.clip.mediaID })
        XCTAssertEqual(draft.tracks.flatMap(\.placements).filter { $0.clip.textStyle?.content == "旁白标题" }.count, 1)
        let previous = try XCTUnwrap(draft.speechCut)
        _ = draft.addText(at: 0)
        let placed = draft.placements
        XCTAssertThrowsError(try draft.applySpeechCut(previous))
        XCTAssertEqual(placed, draft.placements)
    }
}

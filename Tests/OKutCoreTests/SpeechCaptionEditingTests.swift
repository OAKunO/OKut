import XCTest
@testable import OKutCore

final class SpeechCaptionEditingTests: XCTestCase {
    func testConvertExistingGeneratedCaptionsWithoutChangingEditsOrTiming() throws {
        var draft = Draft()
        let audio = Media(url: URL(fileURLWithPath: "/tmp/simplified-existing.wav"), start: 0,
                          duration: 240_000, canvas: .standard, hasAudio: true, kind: .audio)
        draft.append(audio)
        let title = draft.addText(at: 0)
        XCTAssertTrue(draft.editText(title.id) { $0.content = "影片標題" })

        var session = SpeechCutSession(input: .timeline(draft.speechCutTimeline))
        try session.receive(.init(units: [.init(character: "畫", time: 6_000..<12_000),
                                         .init(character: "質", time: 12_000..<18_000)]))
        session.selected = [0, 1]
        let generated = try draft.updateSpeechCutCaptions(session)
        let olderJSON = String(decoding: try JSONEncoder().encode(draft), as: UTF8.self)
            .replacingOccurrences(of: "画质", with: "畫質")
        var older = try JSONDecoder().decode(Draft.self, from: Data(olderJSON.utf8))
        let old = try XCTUnwrap(older.placements.first { $0.id == generated.id })
        XCTAssertEqual(old.clip.textStyle?.content, "畫質")
        XCTAssertTrue(older.canResumeSpeechCut(try XCTUnwrap(older.speechCut)))

        // An older editor may have converted the visible text while leaving the
        // original caption record and the saved cut written in Traditional Chinese.
        XCTAssertTrue(older.editText(generated.id) { $0.content = "画质" })
        XCTAssertFalse(older.canResumeSpeechCut(try XCTUnwrap(older.speechCut)))
        XCTAssertEqual(older.simplifySpeechCaptions(), 1)
        let converted = try XCTUnwrap(older.placements.first { $0.id == generated.id })
        XCTAssertEqual(converted.clip.textStyle?.content, "画质")
        XCTAssertEqual(converted.clip.textStyle?.captionTiming?.text, "画质")
        XCTAssertEqual(converted.clip.textStyle?.captionTiming?.units, old.clip.textStyle?.captionTiming?.units)
        XCTAssertEqual(converted.clip.textStyle?.transform, old.clip.textStyle?.transform)
        XCTAssertEqual(converted.position..<converted.end, old.position..<old.end)
        XCTAssertEqual(older.placements.first { $0.id == title.id }?.clip.textStyle?.content, "影片標題")
        XCTAssertEqual(older.audioTracks, draft.audioTracks)
        XCTAssertTrue(older.canResumeSpeechCut(try XCTUnwrap(older.speechCut)))
        XCTAssertEqual(older.simplifySpeechCaptions(), 0)
    }

    func testCaptionHandoffsUsePictureCutsOrMidpointsOnTheProjectFrameGrid() throws {
        let canvas = Canvas(width: 1920, height: 1080, frameTicks: 1001)
        let times: [Range<Int64>] = [11_000..<30_410, 67_093..<83_101,
                                     143_101..<161_000, 221_001..<235_000]
        var alignment: [SpeechAlignment.Unit] = []
        for (letter, time) in zip("甲乙丙丁", times) {
            alignment.append(.init(character: letter, time: time))
            alignment.append(.init(character: "，", time: nil))
        }
        for hasPictureCut in [false, true] {
            var draft = Draft()
            let picture = draft.append(Media(url: nil, start: 6_000, duration: 250_000, canvas: canvas, hasAudio: true))
            let grid = draft.frameGrid
            XCTAssertEqual(grid.frameTicks, 1001)
            let cut = grid.nearest(to: 56_000)
            if hasPictureCut {
                // A cut in the long pause must not extend either subtitle.
                XCTAssertNotNil(draft.split(picture, at: grid.nearest(to: 193_000)))
                XCTAssertNotNil(draft.split(picture, at: cut))
            }
            _ = draft.addText(at: grid.nearest(to: 48_000))
            let pictureBefore = draft.tracks, audioBefore = draft.audioTracks
            let audio = try XCTUnwrap(audioBefore.first?.placements.first)
            _ = try draft.addSpeechCaptions(.init(units: alignment), to: audio)
            let titles = draft.tracks[0].placements
            XCTAssertEqual(titles.count, 4)
            guard titles.count == 4 else { return }
            let joins = [hasPictureCut ? cut : grid.nearest(to: (30_410 + 67_093) / 2),
                         grid.nearest(to: 83_101 + 30_000)]
            XCTAssertEqual(Array(titles.prefix(2)).map(\.end), joins)
            XCTAssertEqual(Array(titles[1...2]).map(\.position), joins)
            XCTAssertEqual(titles[0].position, grid.nearest(to: times[0].lowerBound))
            XCTAssertEqual(titles[2].end, grid.nearest(to: times[2].upperBound))
            XCTAssertEqual(titles[3].position, grid.nearest(to: times[3].lowerBound))
            XCTAssertEqual(titles[3].end, grid.nearest(to: times[3].upperBound))
            for (title, time) in zip(titles, times) {
                let timing = try XCTUnwrap(title.clip.textStyle?.captionTiming)
                let word = try XCTUnwrap(timing.units.first)
                XCTAssertEqual(word.start + title.position, time.lowerBound)
                XCTAssertEqual(word.end + title.position, time.upperBound)
                XCTAssertEqual(word.sourceStart, time.lowerBound + audio.clip.start)
                XCTAssertEqual(word.sourceEnd, time.upperBound + audio.clip.start)
                XCTAssertEqual(timing.audioClipID, audio.id)
                XCTAssertEqual(draft.media.first { $0.id == title.clip.mediaID }?.duration, title.clip.duration)
            }
            XCTAssertEqual(Array(draft.tracks.dropFirst()), pictureBefore)
            XCTAssertEqual(draft.audioTracks, audioBefore)
        }
    }

    let transcript = "我做了一个被单词的软件它叫Revolve然后我把查词和复习放在了一起这样每天都能按时复习"
    let manuscript = "我做了一个背单词的软件，它叫 WordA。然后我把查词和复习放在了一起，这样每天都能按时复习。"
    let expected = ["我做了一个背单词的软件", "它叫WordA", "然后我把查词和复习放在了一起", "这样每天都能按时复习"]
    let suggestion = SpeechSuggestion(keep: [.init(start: 0, end: 43, first: "我", last: "习")],
                                      corrections: [.init(start: 5, end: 5, heard: "被", text: "背"),
                                                    .init(start: 13, end: 19, heard: "Revolve", text: "WordA")],
                                      breakBefore: [11, 20, 34])

    func testCorrectionAndSubtitleBoundariesDoNotCreateMediaCuts() throws {
        for mix in [false, true] {
            var draft = Draft()
            let id = draft.append(Media(url: URL(fileURLWithPath: "/tmp/OKut-subtitles.mov"), start: 6_000,
                                        duration: 450_000, canvas: .standard, hasAudio: true))
            var session = mix ? SpeechCutSession(input: .timeline(draft.speechCutTimeline))
                              : SpeechCutSession(source: try XCTUnwrap(draft.speechCutSource(for: id)))
            var units: [SpeechAlignment.Unit] = []
            for (i, c) in transcript.enumerated() {
                let start = Int64(i * 8_000 + 12_000)
                units.append(.init(character: c, time: start..<(start + 4_000)))
            }
            session.manuscript = manuscript
            try session.receive(.init(units: units))
            try session.useSuggestion(suggestion)
            let rawIDs = session.selectedOriginalIDs
            XCTAssertEqual(rawIDs, Set(0..<44))
            XCTAssertEqual(session.phrases.map { $0.glyphs.map(\.text).joined() }.joined(), expected.joined())
            let name = try XCTUnwrap(session.phrases.flatMap(\.glyphs).first { $0.text == "WordA" })
            XCTAssertEqual(name.time, 116_000..<168_000)
            XCTAssertEqual(name.originalIDs, 13...19)
            try session.useSuggestion(suggestion, polishOnly: true)
            XCTAssertEqual(session.selectedOriginalIDs, rawIDs)
            let audioBefore = draft.audioTracks, pictureBefore = draft.tracks
            _ = try draft.updateSpeechCutCaptions(session)
            XCTAssertEqual(draft.audioTracks, audioBefore)
            XCTAssertEqual(draft.tracks.dropFirst().map { $0 }, pictureBefore)
            XCTAssertEqual(draft.tracks[0].placements.compactMap { $0.clip.textStyle?.content }, expected)
            let first = try XCTUnwrap(draft.tracks[0].placements.first)
            XCTAssertEqual(first.position, 12_000)
            session = try XCTUnwrap(draft.speechCut)
            _ = try draft.applySpeechCut(session)
            XCTAssertEqual(draft.audioTracks.flatMap(\.placements).count, 1)
            XCTAssertEqual(draft.tracks.filter { $0.kind == .video }.flatMap(\.placements).count, 1)
            let titles = draft.tracks[0].placements
            XCTAssertEqual(titles.compactMap { $0.clip.textStyle?.content }, expected)
            XCTAssertTrue(zip(titles, titles.dropFirst()).allSatisfy { $0.end == $1.position })
            let nameTiming = try XCTUnwrap(titles[1].clip.textStyle?.captionTiming?.units.last)
            XCTAssertEqual(nameTiming.spoken, "Revolve")
            XCTAssertEqual(nameTiming.sourceStart, 116_000 + (mix ? 0 : 6_000))
            XCTAssertEqual(nameTiming.sourceEnd, 168_000 + (mix ? 0 : 6_000))
            let videos = draft.tracks.filter { $0.kind == .video }, audio = draft.audioTracks
            draft = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
            session = try XCTUnwrap(draft.speechCut)
            session.selected.remove(session.phrases[0].glyphs[0].id)
            _ = try draft.updateSpeechCutCaptions(session)
            XCTAssertEqual(draft.audioTracks, audio)
            XCTAssertEqual(draft.tracks.filter { $0.kind == .video }, videos)
            XCTAssertEqual(draft.tracks[0].placements.count, 4)
            XCTAssertEqual(draft.tracks[0].placements.first?.clip.textStyle?.content, "做了一个背单词的软件")
            XCTAssertTrue(draft.canResumeSpeechCut(try XCTUnwrap(draft.speechCut)))
        }
    }

    func testLocalPhrasingWithoutPunctuationPreservesEveryWordAndTime() {
        let text = "我每天都会在学校里面练习听力然后用WordA来记录刚刚学会的英语单词这样下一次我就能更快找到它们"
        let units: [SpeechAlignment.Unit] = text.enumerated().map { i, c in
            let t = Int64(i * 8_000)
            return .init(character: c, time: t..<(t + 4_000))
        }
        let captions = SpeechAlignment(units: units).captions(readable: true)
        XCTAssertEqual(captions.map(\.text).joined(), text)
        XCTAssertGreaterThan(captions.count, 2)
        XCTAssertTrue(captions.contains { $0.text.contains("WordA") })
        XCTAssertTrue(captions.contains { $0.text.hasPrefix("然后") })
        XCTAssertEqual(captions.flatMap(\.units).map(\.time), units.compactMap(\.time))
    }

    func testMixedScriptCorrectionKeepsRecordedIntervalAndRawSelectionAfterReopen() throws {
        var draft = Draft()
        let id = draft.append(Media(url: URL(fileURLWithPath: "/tmp/voice.mov"), start: 0,
                                    duration: 180_000, canvas: .standard, hasAudio: true))
        var session = SpeechCutSession(source: try XCTUnwrap(draft.speechCutSource(for: id)))
        session.manuscript = "练口语的工具"
        let spoken = "练Core语的工具"
        try session.receive(.init(units: spoken.enumerated().map { index, char in
            let t = Int64(index * 9_000)
            return .init(character: char, time: t..<(t + 9_000))
        }))
        let keep = SpeechKeepRange(start: 0, end: 8, first: "练", last: "具")
        let edit = SpeechSuggestion.Correction(start: 0, end: 5, heard: "练Core语", text: "练口语")
        try session.useSuggestion(.init(keep: [keep], corrections: [edit]))
        let restored = try JSONDecoder().decode(SpeechCutSession.self, from: JSONEncoder().encode(session))
        let grid = restored.phrases.flatMap(\.glyphs)
        XCTAssertEqual(grid.map(\.text).joined(), "练口语的工具")
        XCTAssertEqual(grid[1].heard, "Core")
        XCTAssertEqual(grid[1].originalIDs, 1...4)
        XCTAssertEqual(grid[1].time, 9_000..<45_000)
        XCTAssertEqual(grid[2].time, 45_000..<54_000)
        XCTAssertEqual(restored.selectedOriginalIDs, Set(0...8))
        _ = try draft.applySpeechCut(restored)
        let captions = draft.tracks.flatMap(\.placements).compactMap { $0.clip.textStyle }
        XCTAssertEqual(captions.map(\.content).joined(), "练口语的工具")
        XCTAssertEqual(captions.first?.captionTiming?.units.first(where: { $0.spoken == "Core" })?.sourceEnd, 45_000)
    }

    func testOffScriptCorrectionsRequireMatchingMandarinReadings() {
        var suggestion = SpeechSuggestion(keep: [], corrections: [
            .init(start: 0, end: 1, heard: "体样", text: "体验"),
            .init(start: 2, end: 3, heard: "愉悦", text: "欢喜"),
            .init(start: 4, end: 5, heard: "歪辅", text: "WiFi")
        ])
        suggestion.verifySpellings(in: "我用 WiFi 分享自己的体会")
        XCTAssertEqual(suggestion.corrections.map(\.text), ["体验", "WiFi"])
    }
}

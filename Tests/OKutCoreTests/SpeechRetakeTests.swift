import XCTest
@testable import OKutCore

final class SpeechRetakeTests: XCTestCase {
    func testSelectingLaterReadingKeepsWordingAndSourceClockAfterReopening() throws {
        var draft = Draft()
        let file = Media(url: URL(fileURLWithPath: "/tmp/voice.mov"), start: 12_000,
                         duration: 600_000, canvas: .standard, hasAudio: true)
        let clip = draft.append(file)
        var session = SpeechCutSession(source: try XCTUnwrap(draft.speechCutSource(for: clip)))
        session.manuscript = "我今天很开心"
        let words = "我今我今天非常愉悦"
        let units: [SpeechAlignment.Unit] = words.enumerated().map { index, character in
            let time = Int64(index * 8_000 + (index < 2 ? 0 : 84_000))
            return .init(character: character, time: time..<(time + 8_000))
        }
        try session.receive(.init(units: units))
        let layout = session.phrases
        try session.selectOriginalRanges([.init(start: 2, end: 8, first: "我", last: "悦")])
        draft.speechCut = session
        session = try JSONDecoder().decode(SpeechCutSession.self, from: JSONEncoder().encode(session))
        XCTAssertEqual(session.selectedOriginalIDs, Set(2...8))
        XCTAssertEqual(session.phrases, layout)
        XCTAssertEqual(draft.audioTracks[0].placements[0].clip.start, file.start)
        XCTAssertEqual(draft.tracks.count, 1)

        let before = session.selected
        XCTAssertThrowsError(try session.selectOriginalRanges([.init(start: 0, end: 8, first: "错", last: "悦")]))
        XCTAssertEqual(session.selected, before)
        _ = try draft.applySpeechCut(session)
        let captions = draft.tracks.flatMap(\.placements).compactMap { $0.clip.textStyle }
        XCTAssertEqual(captions.map(\.content).joined(), "我今天非常愉悦")
        XCTAssertEqual(captions.first?.captionTiming?.units.first?.sourceStart, file.start + 100_000)
    }

    func testSelectingPartOfAPreviouslyPolishedTokenKeepsExactOriginalCharacters() throws {
        var draft = Draft()
        let media = Media(url: URL(fileURLWithPath: "/tmp/voice.wav"), start: 0,
                          duration: 90_000, canvas: .standard, hasAudio: true)
        let id = draft.append(media)
        var session = SpeechCutSession(source: try XCTUnwrap(draft.speechCutSource(for: id)))
        session.manuscript = "WordA好"
        let units: [SpeechAlignment.Unit] = "Revolve好".enumerated().map { i, c in
            let t = Int64(i * 6_000)
            return .init(character: c, time: t..<(t + 6_000))
        }
        try session.receive(.init(units: units))
        try session.useSuggestion(.init(keep: [], corrections: [.init(start: 0, end: 6, heard: "Revolve", text: "WordA")]), polishOnly: true)
        try session.useSuggestion(.init(keep: [.init(start: 0, end: 7, first: "R", last: "好")]))
        XCTAssertEqual(session.phrases[0].glyphs[0].text, "WordA")
        try session.useSuggestion(.init(keep: [.init(start: 4, end: 7, first: "l", last: "好")]))
        XCTAssertEqual(session.selectedOriginalIDs, Set(4...7))
    }
}

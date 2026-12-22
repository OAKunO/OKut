import XCTest
@testable import OKutCore

final class SpeechAcousticReviewTests: XCTestCase {
    func testReviewKeepsCutsOriginalGridAndUnrelatedCorrections() throws {
        var draft = Draft()
        let id = draft.append(Media(url: URL(fileURLWithPath: "/tmp/review.mov"), start: 0,
                                    duration: 240_000, canvas: .standard, hasAudio: true))
        var session = SpeechCutSession(source: try XCTUnwrap(draft.speechCutSource(for: id)))
        let text = "嗯我看这个时候就看到面包惦"
        try session.receive(.init(units: text.enumerated().map { i, c in
            let start = Int64(i * 10_000)
            return .init(character: c, time: start..<(start + 9_000))
        }))
        let end = text.count - 1
        try session.useSuggestion(.init(keep: [.init(start: 1, end: end, first: "我", last: "惦")],
                                        corrections: [.init(start: end, end: end, heard: "惦", text: "店")]))
        let wordTimes = [SpeechAlternativeWord(text: "个", start: 0.68, end: 0.79),
                         .init(text: "时候", start: 0.82, end: 1.13),
                         .init(text: "呢", start: 1.15, end: 1.20)]
        let revised = try session.reviewingAcousticCorrections([
            .init(start: 4, end: 6, heard: "个时候", text: "个时候呢", timing: wordTimes)
        ], grid: draft.frameGrid)
        XCTAssertEqual(revised.selectedOriginalIDs, session.selectedOriginalIDs)
        XCTAssertEqual(revised.originalPhrases, session.originalPhrases)
        XCTAssertEqual(revised.spans(grid: draft.frameGrid).map(\.range), session.spans(grid: draft.frameGrid).map(\.range))
        XCTAssertThrowsError(try session.reviewingAcousticCorrections([
            .init(start: 0, end: 1, heard: "嗯我", text: "我要")
        ], grid: draft.frameGrid))
        _ = try draft.applySpeechCut(revised)
        let captions = draft.tracks.flatMap(\.placements).compactMap { $0.clip.textStyle?.content }
        XCTAssertEqual(captions.joined(), "我看这个时候呢就看到面包店")
        let timed = draft.tracks.flatMap(\.placements).compactMap { $0.clip.textStyle?.captionTiming }
        XCTAssertTrue(timed.flatMap(\.units).contains { $0.sourceStart == 69_000 && $0.sourceEnd == 72_000 })
        XCTAssertEqual(try JSONDecoder().decode(SpeechCutSession.self, from: JSONEncoder().encode(revised)), revised)
    }
}

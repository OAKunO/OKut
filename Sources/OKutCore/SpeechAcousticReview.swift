import Foundation

extension SpeechSelectionClient {
    package static func reviewAcousticAlternatives(for session: SpeechCutSession, grid: FrameGrid, document: URL? = nil, route: ChatModelRoute? = nil, usage: ChatUsageHandler? = nil) async throws -> SpeechCutSession {
        guard session.currentRecognition, !session.selected.isEmpty,
              let words = session.acousticAlternatives, !words.isEmpty else { return session }
        let spoken = ManuscriptAlignment.spokenText(from: session.manuscript)
        let phraseOfSource = session.originalPhrases.flatMap { phrase in phrase.glyphs.map { _ in phrase.id } }
        let selected: [[String: Any]] = session.phrases.flatMap(\.glyphs).compactMap { glyph in
            guard session.selected.contains(glyph.id), phraseOfSource.indices.contains(glyph.originalIDs.lowerBound),
                  phraseOfSource.indices.contains(glyph.originalIDs.upperBound) else { return nil }
            return ["id": glyph.id, "first": glyph.originalIDs.lowerBound, "last": glyph.originalIDs.upperBound,
                    "phrase": phraseOfSource[glyph.originalIDs.lowerBound], "text": glyph.text,
                    "heard": glyph.heard ?? glyph.text,
                    "start": EditTime.seconds(glyph.time.lowerBound), "end": EditTime.seconds(glyph.time.upperBound)]
        }
        let candidates: [[String: Any]] = words.map { ["text": $0.text, "start": $0.start, "end": $0.end] }
        let response = try await request(tool: "review_speech_variants",
                                         arguments: ["manuscript": spoken, "glyphs": selected, "alternatives": candidates], document: document, route: route, usage: usage)
        return try session.reviewingAcousticCorrections(response.corrections, grid: grid)
    }
}

extension SpeechCutSession {
    package func hasSameSelectedCuts(as other: Self, grid: FrameGrid) -> Bool {
        selectedOriginalIDs == other.selectedOriginalIDs &&
            spans(grid: grid, withUnits: false).map(\.range) == other.spans(grid: grid, withUnits: false).map(\.range)
    }

    func reviewingAcousticCorrections(_ edits: [SpeechSuggestion.Correction], grid: FrameGrid) throws -> Self {
        guard !edits.isEmpty else { return self }
        let raw = originalPhrases.flatMap(\.glyphs)
        let selectedIDs = selectedOriginalIDs
        let kept = spans(grid: grid, withUnits: false).map(\.range)
        var previous = -1
        for edit in edits {
            guard previous < edit.start, edit.start <= edit.end, edit.end < raw.count,
                  (edit.start...edit.end).allSatisfy(selectedIDs.contains),
                  raw[edit.start...edit.end].map(\.text).joined() == edit.heard else {
                throw SpeechSelectionError.invalidResult
            }
            if let words = edit.timing {
                // Caption evidence beyond a real media cut cannot describe audible output.
                guard let first = words.first, let last = words.last,
                      words.allSatisfy({ $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end >= $0.start }),
                      zip(words, words.dropFirst()).allSatisfy({ $0.start <= $1.start && $0.end <= $1.end }),
                      kept.contains(where: { EditTime.seconds($0.lowerBound) <= first.start + 0.00002 &&
                          EditTime.seconds($0.upperBound) >= last.end - 0.00002 }) else { return self }
            }
            previous = edit.end
        }
        let previousEdits = displayedCorrections.filter { old in
            !edits.contains { $0.start <= old.end && old.start <= $0.end }
        }
        let breaks = phrases.dropFirst().compactMap { $0.glyphs.first?.originalIDs.lowerBound }
        let overlay = SpeechSuggestion(keep: [], corrections: (edits + previousEdits).sorted { $0.start < $1.start },
                                       breakBefore: breaks)
        var revised = self
        try revised.useSuggestion(overlay, polishOnly: true)
        guard revised.hasSameSelectedCuts(as: self, grid: grid) else { return self }
        return revised
    }
}

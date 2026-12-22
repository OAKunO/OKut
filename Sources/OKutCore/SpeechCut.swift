import Foundation

package struct SpeechCutGlyph: Codable, Equatable, Identifiable {
    package let id: Int
    package let text: String
    let prefix: String
    package let time: Range<Int64>
    var sourceIDs: ClosedRange<Int>? = nil
    package var heard: String? = nil
    // The edit clock above remains tied to the originally selected Whisper cells.
    // A second decoding can supply a different display clock for whole spoken words.
    var captionWords: [SpeechAlternativeWord]? = nil
    var originalIDs: ClosedRange<Int> { sourceIDs ?? id...id }

    func unit(relativeTo base: Int64 = 0, manuscript: ManuscriptClause?) -> SpeechAlignment.Unit {
        .init(character: text.first!, time: (time.lowerBound - base)..<(time.upperBound - base),
              manuscript: manuscript, display: text, spoken: heard)
    }

    func captionUnits(relativeTo base: Int64, manuscript: ManuscriptClause?) -> [SpeechAlignment.Unit] {
        guard let words = captionWords else { return [unit(relativeTo: base, manuscript: manuscript)] }
        return words.map { word in
            let start = Int64((word.start * Double(EditTime.scale)).rounded()) - base
            let end = Int64((word.end * Double(EditTime.scale)).rounded()) - base
            return .init(character: word.text.first!, time: start..<end, manuscript: manuscript, display: word.text)
        }
    }
}

package struct SpeechCutPhrase: Codable, Equatable, Identifiable {
    package var id: Int { glyphs[0].id }
    package let glyphs: [SpeechCutGlyph]
    package let manuscript: ManuscriptClause?
}

package struct SpeechCutItem: Codable, Equatable {
    package let trackID: UUID
    package let placement: PlacedClip
}

package struct SpeechCutSource: Codable, Equatable {
    package let audio: SpeechCutItem
    package let videos: [SpeechCutItem]
}

package struct SpeechCutTimeline: Codable, Equatable {
    package internal(set) var tracks: [TimelineTrack]
    package let audioTracks: [TimelineTrack]
    let media: [Media]
    package var duration: Int64 { max(tracks.map(\.end).max() ?? 0, audioTracks.map(\.end).max() ?? 0) }
    package var mix: TimelineSpeechAudio { TimelineSpeechAudio(duration: duration, audioTracks: Draft.playbackAudioTracks(visual: tracks, audio: audioTracks), library: media) }
}

package enum SpeechCutInput: Codable, Equatable {
    case clip(SpeechCutSource)
    case timeline(SpeechCutTimeline)

    private enum CodingKeys: String, CodingKey { case timeline }

    package init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        if fields.contains(.timeline) {
            self = .timeline(try fields.decode(SpeechCutTimeline.self, forKey: .timeline))
        } else {
            self = .clip(try SpeechCutSource(from: decoder))
        }
    }

    package func encode(to encoder: Encoder) throws {
        switch self {
        case .clip(let source): try source.encode(to: encoder)
        case .timeline(let timeline):
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(timeline, forKey: .timeline)
        }
    }

    package var origin: Int64 {
        switch self {
        case .clip(let source): source.audio.placement.position
        case .timeline: 0
        }
    }

    package var duration: Int64 {
        switch self {
        case .clip(let source): source.audio.placement.clip.duration
        case .timeline(let timeline): timeline.duration
        }
    }
}

// Derive each drag range from the selection at mouse-down so reversing restores skipped cells.
package struct SpeechGlyphRangeSelection {
    private let original: Set<Int>
    package let anchor: Int
    private let keeps: Bool

    package init(at glyph: Int, selection: Set<Int>, extendingFrom previous: Int?) {
        original = selection
        anchor = previous ?? glyph
        keeps = previous.map(selection.contains) ?? !selection.contains(glyph)
    }

    package func through(_ glyph: Int) -> Set<Int> {
        let range = min(anchor, glyph)...max(anchor, glyph)
        return keeps ? original.union(range) : original.subtracting(range)
    }
}

package enum SpeechCutError: LocalizedError {
    case emptySelection, silentSelection, changedResult, occupied, obsolete
    package var errorDescription: String? {
        switch self {
        case .emptySelection: "请至少选一个要保留的字。"
        case .silentSelection: "所选字格落在静音区间，请核对选字或重新识别口播。"
        case .changedResult: "上次剪出的片段已在时间线上改动。请从当前片段重新开始选字。"
        case .occupied: "所选内容会覆盖同轨的其他片段。请缩短选区，或先在时间线上腾出位置。"
        case .obsolete: "口播片段或关联画面已改动，请重新打开当前片段。"
        }
    }
}

package struct SpeechAlternativeWord: Codable, Equatable, Sendable {
    package let text: String
    package let start: Double
    package let end: Double
}

package struct SpeechCutSession: Codable, Equatable {
    package internal(set) var source: SpeechCutInput
    package var manuscript = ""
    package var vocabulary = ""
    package var phrases: [SpeechCutPhrase] = []
    var rawPhrases: [SpeechCutPhrase]?
    var originalPhrases: [SpeechCutPhrase] { rawPhrases ?? phrases }
    package var selected = Set<Int>()
    package var includeCaptions = true
    package var recognizedManuscript: String?
    package var recognizedVocabulary: String?
    var recognizedReferenceTerms: String?
    private var recognitionRevision: Int?
    package var acousticAlternatives: [SpeechAlternativeWord]?
    package var acousticAlternativeBlocks: [Int]?
    package var applied: [SpeechCutItem]?

    package var pauseMap: SpeechPauseMap?
    package var hasCurrentPauseMap: Bool { pauseMap?.isCurrent == true }
    var appliedTrackIDs: [UUID]?
    var appliedRanges: [Range<Int64>]?
    package internal(set) var generatedCaptionIDs: Set<UUID>?
    package init(source: SpeechCutSource) { self.source = .clip(source) }
    package init(input: SpeechCutInput) { self.source = input }

    package var currentRecognition: Bool {
        !phrases.isEmpty && vocabulary == recognizedVocabulary
    }

    // A plain Whisper grid (including drafts saved before manuscript terms existed)
    // can be compared to any script. A hinted grid records the terms actually used.
    package var reusableForManuscript: Bool {
        currentRecognition && recognitionRevision == 1 && (recognizedReferenceTerms == nil || recognizedReferenceTerms == referenceTerms)
    }

    package var referenceTerms: String {
        let pattern = #"[A-Za-z][A-Za-z0-9]*(?:[.-][A-Za-z0-9]+)*|[0-9零〇一二两三四五六七八九十百千万亿]+(?:年级|级|届|代|版|[万亿])"#
        // English prose is context for the later selection pass. Whisper only needs isolated terms.
        let text = ManuscriptAlignment.spokenText(from: manuscript).replacingOccurrences(
            of: #"(?:[A-Za-z][A-Za-z0-9.-]*[ \t]+){3,}[A-Za-z][A-Za-z0-9.-]*"#,
            with: " ", options: .regularExpression)
        var rest = text[...]
        var seen = Set<String>()
        var terms = [String]()
        var length = 0
        while let match = rest.range(of: pattern, options: .regularExpression) {
            let term = String(rest[match])
            rest = rest[match.upperBound...]
            guard term.count <= 32, seen.insert(term.lowercased()).inserted else { continue }
            length += term.count + 1
            if terms.count == 24 || length > 240 { break }
            terms.append(term)
        }
        return terms.joined(separator: "、")
    }

    // A changed manuscript can be compared against the same audio and glyph IDs.
    package var currentManuscript: Bool { manuscript == recognizedManuscript }

    private func checkedIDs(_ ranges: [SpeechKeepRange]) throws -> Set<Int> {
        let glyphs = originalPhrases.flatMap(\.glyphs)
        var previous = -1
        var proposed = Set<Int>()
        for span in ranges {
            guard previous < span.start, span.start <= span.end, glyphs.indices.contains(span.end),
                  glyphs[span.start].id == span.start, glyphs[span.end].id == span.end,
                  glyphs[span.start].text == span.first, glyphs[span.end].text == span.last else {
                throw SpeechSelectionError.invalidResult
            }
            proposed.formUnion(glyphs[span.start...span.end].map(\.id))
            previous = span.end
        }
        return proposed
    }

    /// Apply checkmarks to the existing display, including grids polished by an earlier edit.
    package mutating func selectOriginalRanges(_ ranges: [SpeechKeepRange]) throws {
        let ids = try checkedIDs(ranges)
        let display = phrases.flatMap(\.glyphs)
        let splitsCell = display.contains { cell in
            let span = cell.originalIDs
            return span.count > 1 && span.contains(where: ids.contains) && !span.allSatisfy(ids.contains)
        }
        if splitsCell {
            // Expand only partially selected merged tokens back to their timed Whisper characters.
            let breaks = phrases.dropFirst().compactMap { $0.glyphs.first?.originalIDs.lowerBound }
            let layout = try SpeechGridRevision(phrases: originalPhrases,
                suggestion: .init(keep: [], corrections: displayedCorrections, breakBefore: breaks), selected: ids)
            phrases = layout.phrases
            selected = layout.selected
        } else {
            selected = Set(display.filter { ids.contains($0.originalIDs.lowerBound) }.map(\.id))
        }
    }

    package mutating func useSuggestion(_ suggestion: SpeechSuggestion, polishOnly: Bool = false) throws {
        let raw = originalPhrases
        let proposed = polishOnly ? selectedOriginalIDs : try checkedIDs(suggestion.keep)
        var combined = suggestion
        if !polishOnly, currentManuscript {
            // Selection reviews cover the new keep ranges. Preserve earlier spellings if
            // this review didn't replace them, including words outside the new selection.
            let prior = displayedCorrections.filter { old in
                !suggestion.corrections.contains { $0.start <= old.end && old.start <= $0.end }
            }
            combined.corrections = (suggestion.corrections + prior).sorted { $0.start < $1.start }
        }
        let revised = try SpeechGridRevision(phrases: raw, suggestion: combined, selected: proposed)
        rawPhrases = raw
        phrases = revised.phrases
        selected = revised.selected
    }

    var displayedCorrections: [SpeechSuggestion.Correction] {
        phrases.flatMap(\.glyphs).compactMap { cell in
            guard let heard = cell.heard else { return nil }
            return .init(start: cell.originalIDs.lowerBound, end: cell.originalIDs.upperBound, heard: heard, text: cell.text,
                         timing: cell.captionWords)
        }
    }

    var selectedOriginalIDs: Set<Int> {
        Set(phrases.flatMap(\.glyphs).filter { selected.contains($0.id) }.flatMap(\.originalIDs))
    }

    package mutating func receive(_ speech: SpeechAlignment, referenceTerms: String? = nil) throws {
        var nextID = 0
        let result = speech.captions().map { caption in
            let characters = Array(caption.text)
            var lastOffset = -1
            let glyphs = caption.units.map { unit in
                defer { nextID += 1; lastOffset = unit.offset }
                return SpeechCutGlyph(id: nextID, text: String(characters[unit.offset]),
                                      prefix: String(characters[(lastOffset + 1)..<unit.offset]), time: unit.time)
            }
            return SpeechCutPhrase(glyphs: glyphs, manuscript: caption.manuscript)
        }
        guard !result.isEmpty else { throw SpeechAlignmentError.noCompleteCaptions }
        // Keep checkmarks across manuscript-only changes when the heard characters and times still match.
        let ids = selectedOriginalIDs
        let old = Set(originalPhrases.flatMap(\.glyphs).filter { ids.contains($0.id) }.map(GlyphKey.init))
        let kept = Set(result.flatMap(\.glyphs).filter { old.contains(GlyphKey($0)) }.map(\.id))
        let layout = try SpeechGridRevision(phrases: result, suggestion: .init(keep: []), selected: kept)
        rawPhrases = result
        phrases = layout.phrases
        selected = layout.selected
        recognizedManuscript = manuscript
        recognizedVocabulary = vocabulary
        recognizedReferenceTerms = referenceTerms
        recognitionRevision = 1
        if let measured = speech.measuredPauses { pauseMap = measured }
        acousticAlternatives = nil
        acousticAlternativeBlocks = nil
    }

    private struct GlyphKey: Hashable {
        let text: String
        let time: Range<Int64>
        init(_ glyph: SpeechCutGlyph) {
            text = SpeechAlignment.simplifiedChinese(glyph.text)
            time = glyph.time
        }
    }

    struct Span {
        var range: Range<Int64> // Local to the original timeline clip, at project frame boundaries.
        var units: [SpeechAlignment.Unit]
        var captionCount = 1

        /// A Whisper cell may straddle a removed pause. Assign it once, to the piece
        /// with the most overlap, and express its timing in that piece's local clock.
        func projected(onto pieces: [Range<Int64>]) -> [Span] {
            if pieces == [range] { return [self] }
            var spans = pieces.map { Span(range: $0, units: []) }
            guard !pieces.isEmpty, !units.isEmpty else { return spans }
            var index = 0
            var punctuation: [SpeechAlignment.Unit] = []
            for unit in units {
                guard let time = unit.time else { punctuation.append(unit); continue }
                let a = range.lowerBound + time.lowerBound, b = range.lowerBound + time.upperBound
                func score(_ piece: Range<Int64>) -> Int64 {
                    min(b, piece.upperBound) - max(a, piece.lowerBound)
                }
                while index + 1 < pieces.count, pieces[index + 1].lowerBound <= a { index += 1 }
                for candidate in (index + 1)..<pieces.count {
                    if score(pieces[candidate]) > score(pieces[index]) { index = candidate }
                    if pieces[candidate].lowerBound > b { break }
                }
                let piece = pieces[index]
                let start = max(piece.lowerBound, min(a, piece.upperBound - 1))
                let end = min(piece.upperBound, max(start + 1, b))
                if !spans[index].units.isEmpty { spans[index].units += punctuation }
                punctuation.removeAll(keepingCapacity: true)
                spans[index].units.append(.init(character: unit.character,
                    time: (start - piece.lowerBound)..<(end - piece.lowerBound),
                    manuscript: unit.manuscript, display: unit.display, spoken: unit.spoken))
            }
            return spans
        }
    }

    func spans(grid: FrameGrid, withUnits: Bool = true, joinPhrases: Bool = true, trimPauses: Bool = true) -> [Span] {
        let origin = source.origin
        let duration = source.duration
        let useManuscript = currentManuscript
        let measured = trimPauses && joinPhrases && hasCurrentPauseMap ? pauseMap : nil
        // Handles may recover a soft attack or release, but must stop before a rejected word.
        var starts: [Int: Int64] = [:], ends: [Int: Int64] = [:]
        if let measured {
            let cells = phrases.flatMap(\.glyphs)
            for (a, b) in zip(cells, cells.dropFirst()) {
                let end = a.time.upperBound, start = b.time.lowerBound
                guard end < start else { continue }
                if selected.contains(a.id) && !selected.contains(b.id) {
                    ends[a.id] = measured.guardedEnd(after: end, before: start)
                } else if !selected.contains(a.id) && selected.contains(b.id) {
                    starts[b.id] = max(end, start - SpeechPauseMap.head)
                }
            }
            if let first = cells.first { starts[first.id] = max(0, first.time.lowerBound - SpeechPauseMap.head) }
            if let last = cells.last { ends[last.id] = measured.guardedEnd(after: last.time.upperBound, before: duration) }
        }
        var result: [Span] = []
        var previousID: Int?
        for phrase in phrases {
            var i = 0
            while i < phrase.glyphs.count {
                guard selected.contains(phrase.glyphs[i].id) else { i += 1; continue }
                let first = i
                repeat { i += 1 } while i < phrase.glyphs.count && selected.contains(phrase.glyphs[i].id)
                let run = phrase.glyphs[first..<i]
                let firstGlyph = phrase.glyphs[first]
                let lastGlyph = phrase.glyphs[i - 1]
                let latestFrame = grid.atOrBefore(max(origin, origin + duration - 1)) - origin
                let start = max(0, min(latestFrame, grid.atOrBefore(origin + (starts[firstGlyph.id] ?? firstGlyph.time.lowerBound)) - origin))
                let end = min(duration, max(grid.atOrAfter(origin + (ends[lastGlyph.id] ?? lastGlyph.time.upperBound)) - origin,
                                            start + grid.frameTicks))
                guard start < end else { continue }
                let overlaps = result.last.map { start < $0.range.upperBound } ?? false
                let continuous = previousID.map { $0 + 1 == firstGlyph.id } ?? false
                previousID = lastGlyph.id
                if overlaps || (joinPhrases && continuous) {
                    let last = result.count - 1
                    result[last].range = result[last].range.lowerBound..<max(result[last].range.upperBound, end)
                    // Two runs sharing a frame cannot always carry independent one-frame subtitles.
                    // A spoken boundary is safe when each side has at least one frame available.
                    let requiredFrames = Int64(result[last].captionCount + 1)
                    if withUnits, start > result[last].range.lowerBound,
                       result[last].range.upperBound - result[last].range.lowerBound >= requiredFrames * grid.frameTicks {
                        result[last].units.append(.init(character: "，", time: nil))
                        result[last].captionCount += 1
                    }
                } else { result.append(Span(range: start..<end, units: [])) }
                guard withUnits else { continue }
                let last = result.count - 1
                let base = result[last].range.lowerBound
                for glyph in run {
                    if glyph.id != firstGlyph.id {
                        result[last].units += glyph.prefix.map { .init(character: $0, time: nil) }
                    }
                    result[last].units.append(contentsOf: glyph.captionUnits(relativeTo: base, manuscript: useManuscript ? phrase.manuscript : nil))
                }
            }
        }
        guard let measured else { return result }
        return result.flatMap { span in
            let pieces = measured.audiblePieces(in: span.range, origin: origin, grid: grid)
            return span.projected(onto: pieces)
        }
    }

    package func keptDuration(grid: FrameGrid) -> Int64 {
        spans(grid: grid, withUnits: false).reduce(0) { $0 + $1.range.upperBound - $1.range.lowerBound }
    }
}

extension Draft {
    package func chatSpeechCut(for selection: Set<UUID>) throws -> SpeechCutSession {
        let input: SpeechCutInput
        if selection.isEmpty {
            guard !timelineSpeechAudio.tracks.isEmpty else { throw SpeechAlignmentError.noTimelineAudio }
            if let saved = speechCut, case .timeline = saved.source, canResumeSpeechCut(saved) { return saved }
            input = .timeline(speechCutTimeline)
        } else {
            guard let id = selection.first, let source = speechCutSource(for: id),
                  selection.isSubset(of: Set(([source.audio] + source.videos).map(\.placement.id))) else {
                throw AIVideoError.worker("请选择一段带声口播，或取消选区后按整条时间线剪辑。")
            }
            input = .clip(source)
        }
        if let saved = speechCut, saved.source == input, canResumeSpeechCut(saved) { return saved }
        return SpeechCutSession(input: input)
    }
}

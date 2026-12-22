import Foundation

/// Rebuild the display from the original timed grid, so a second review never corrects a correction.
struct SpeechGridRevision {
    var phrases: [SpeechCutPhrase] = []
    var selected = Set<Int>()

    init(phrases original: [SpeechCutPhrase], suggestion: SpeechSuggestion, selected rawSelection: Set<Int>) throws {
        let count = original.reduce(0) { $0 + $1.glyphs.count }
        var edits: [Int: SpeechSuggestion.Correction] = [:]
        var previous = -1
        for edit in suggestion.corrections {
            guard previous < edit.start, edit.start <= edit.end, edit.end < count, !edit.text.isEmpty else {
                throw SpeechSelectionError.invalidResult
            }
            edits[edit.start] = edit
            previous = edit.end
        }
        let breaks = Set(suggestion.breakBefore)
        var nextID = 0
        for phrase in original {
            var row: [SpeechCutGlyph] = []
            func finishRow() {
                guard !row.isEmpty else { return }
                let units = row.flatMap { glyph in
                    glyph.prefix.map { SpeechAlignment.Unit(character: $0, time: nil) } +
                        [glyph.unit(manuscript: phrase.manuscript)]
                }
                var offset = 0
                for cue in SpeechAlignment(units: units).captions(readable: true) {
                    let end = offset + cue.units.count
                    phrases.append(.init(glyphs: Array(row[offset..<end]), manuscript: phrase.manuscript))
                    offset = end
                }
                row.removeAll(keepingCapacity: true)
            }
            func append(_ text: String, from cells: ArraySlice<SpeechCutGlyph>, captionWords: [SpeechAlternativeWord]? = nil) {
                let first = cells.first!, last = cells.last!
                if breaks.contains(first.id), let left = row.last?.text.last, let right = text.first {
                    let insideWord = first.prefix.isEmpty && left.isASCII && right.isASCII &&
                        (left.isLetter || left.isNumber) && (right.isLetter || right.isNumber)
                    if !insideWord && first.prefix != "." { finishRow() }
                }
                let heard = cells.map(\.text).joined()
                var cell = SpeechCutGlyph(id: nextID, text: text, prefix: first.prefix,
                                          time: first.time.lowerBound..<max(first.time.lowerBound, cells.map(\.time.upperBound).max()!))
                cell.sourceIDs = first.id...last.id
                cell.heard = heard == text ? nil : heard
                cell.captionWords = captionWords
                if rawSelection.contains(first.id) { selected.insert(nextID) }
                row.append(cell)
                nextID += 1
            }
            var i = 0
            while i < phrase.glyphs.count {
                let first = phrase.glyphs[i]
                if let edit = edits[first.id], edit.end <= phrase.glyphs.last!.id {
                    let end = i + edit.end - edit.start + 1
                    let cells = phrase.glyphs[i..<end]
                    guard cells.map(\.text).joined() == edit.heard else { throw SpeechSelectionError.invalidResult }
                    if let words = edit.timing,
                       cells.allSatisfy({ rawSelection.contains($0.id) == rawSelection.contains(first.id) }) {
                        guard words.map(\.text).joined() == edit.text,
                              words.allSatisfy({ !$0.text.isEmpty && $0.start.isFinite && $0.end.isFinite &&
                                  $0.start >= 0 && $0.end >= $0.start && $0.end < Double(Int64.max / Int64(EditTime.scale)) }) else {
                            throw SpeechSelectionError.invalidResult
                        }
                        append(edit.text, from: cells, captionWords: words)
                        i = end
                        continue
                    }
                    let letters = Array(edit.text)
                    if letters.count == cells.count && letters.allSatisfy({ $0.isLetter || $0.isNumber }) {
                        for (pos, letter) in zip(cells.indices, letters) {
                            append(String(letter), from: phrase.glyphs[pos...pos])
                        }
                        i = end
                        continue
                    }
                    // Keep timed matching edges separate. If a spelling has a different number
                    // of letters/syllables, the edited middle shares its real source interval.
                    let validToken = letters.contains { $0.isLetter || $0.isNumber } &&
                        letters.allSatisfy { $0.isLetter || $0.isNumber || " .-'".contains($0) }
                    if validToken {
                        // A Latin name is a single spoken token, even when its first few letters
                        // match the recognizer's English guess.
                        let latin = letters.allSatisfy(\.isASCII)
                        var left = 0, right = 0
                        let shared = min(letters.count, cells.count)
                        if !latin {
                            while left + 1 < shared, cells[i + left].text == String(letters[left]) { left += 1 }
                            while left + right + 1 < shared,
                                  cells[end - 1 - right].text == String(letters[letters.count - 1 - right]) { right += 1 }
                        }
                        let middle = cells[(i + left)..<(end - right)]
                        let state = rawSelection.contains(middle.first!.id)
                        guard middle.allSatisfy({ rawSelection.contains($0.id) == state }) else {
                            append(first.text, from: phrase.glyphs[i...i])
                            i += 1
                            continue
                        }
                        for pos in i..<(i + left) { append(cells[pos].text, from: cells[pos...pos]) }
                        append(String(letters[left..<(letters.count - right)]), from: middle)
                        for pos in (end - right)..<end { append(cells[pos].text, from: cells[pos...pos]) }
                        i = end
                        continue
                    }
                }
                append(first.text, from: phrase.glyphs[i...i])
                i += 1
            }
            finishRow()
        }
    }
}

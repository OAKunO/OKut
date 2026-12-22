import Foundation

/// A reference is attached to recorded speech. A manuscript clause alone never creates a clip.
package struct ManuscriptClause: Codable, Hashable, Sendable {
    package let index: Int
    package let text: String
}

package struct ManuscriptAlignment: Sendable {
    package let speech: SpeechAlignment
    package let matchedCount: Int
    package let clauseCount: Int

    private struct Match {
        let clauseIndex: Int
        let range: Range<Int>
        let weight: Double
        let needsContext: Bool
    }

    private struct Symbol: Hashable {
        let spelling: String
        let pronunciation: String
    }

    private static let digitSpellings: [Character: String] =
        ["零":"0","〇":"0","一":"1","二":"2","两":"2","三":"3","四":"4","五":"5","六":"6","七":"7","八":"8","九":"9"]

    /// Keep the words and line breaks while stripping Markdown presentation.
    package static func spokenText(from text: String) -> String {
        guard let markdown = try? AttributedString(markdown: text) else { return text }
        var result = ""
        var previousBlock: Int?
        for run in markdown.runs {
            let components = run.presentationIntent?.components ?? []
            let block = components.first
            let inline = run.inlinePresentationIntent ?? []
            if run.imageURL != nil || inline.contains(.inlineHTML) || inline.contains(.blockHTML) { continue }
            if case .thematicBreak = block?.kind { continue }

            var words = String(markdown[run.range].characters)
            if inline.contains(.softBreak) || inline.contains(.lineBreak) { words = "\n" }
            if block?.identity != previousBlock {
                if !result.isEmpty, result.last?.isNewline == false { result += "\n" }
                previousBlock = block?.identity
                if case .listItem = components.dropFirst().first?.kind,
                   ["[ ] ", "[x] ", "[X] "].contains(where: { words.hasPrefix($0) }) {
                    words.removeFirst(4)
                }
            }
            result += words
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    package static func clauses(in text: String) -> [String] {
        var result: [String] = []
        var clause = ""
        func finish() {
            let cleaned = clause.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { result.append(cleaned) }
            clause = ""
        }
        for char in spokenText(from: text) {
            if char.isNewline || SpeechAlignment.sentenceEndings.contains(char) { finish() }
            else if !char.isPunctuation { clause.append(char) }
        }
        finish()
        return result
    }

    package static func matchRecording(_ transcript: SpeechAlignment, manuscript: String) async throws -> ManuscriptAlignment {
        try match(transcript, manuscript: manuscript)
    }

    package static func match(_ transcript: SpeechAlignment, manuscript: String) throws -> ManuscriptAlignment {
        let clauses = Self.clauses(in: manuscript)
        guard !clauses.isEmpty else { throw SpeechAlignmentError.emptyManuscript }
        let timed = transcript.units.filter { $0.time != nil }
        guard !timed.isEmpty else { throw SpeechAlignmentError.noCompleteCaptions }
        // Fold width/case, common spoken digits and Mandarin readings for search only.
        // Display text and all time ranges always originate in the actual recording.
        var symbols: [Character: Int] = [:]
        var spellings: [Symbol: Int] = [:]
        var phonetics: [Int] = []
        var readings: [String: Int] = [:]
        func symbol(_ char: Character) -> Int {
            if let cached = symbols[char] { return cached }
            let base = digitSpellings[char] ?? String(char).folding(options: [.caseInsensitive, .widthInsensitive],
                                                                  locale: Locale(identifier: "zh_CN"))
            let han = char.unicodeScalars.contains { $0.properties.isIdeographic }
            let spelling = han ? (base.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? base) : base
            let sound = han && digitSpellings[char] == nil
                ? (spelling.applyingTransform(.mandarinToLatin, reverse: false) ?? spelling) : spelling
            let value = Symbol(spelling: spelling, pronunciation: sound)
            if let id = spellings[value] { symbols[char] = id; return id }
            let id = phonetics.count
            if readings[sound] == nil { readings[sound] = readings.count }
            phonetics.append(readings[sound]!)
            spellings[value] = id
            symbols[char] = id
            return id
        }
        let audio = timed.map { symbol($0.character) }
        let patterns = clauses.map { clause in clause.filter { !$0.isWhitespace && !$0.isPunctuation }.map(symbol) }
        let characters = timed.map(\.character)
        var natural = Set([0, audio.count])
        var wordEdges = natural
        var n = 0
        for unit in transcript.units {
            if unit.time != nil { n += 1 }
            else {
                wordEdges.insert(n)
                if unit.character.isNewline || SpeechAlignment.sentenceEndings.contains(unit.character) { natural.insert(n) }
            }
        }
        let heardText = String(characters)
        var lastIndex = heardText.startIndex
        var letterIndex = 0
        heardText.enumerateSubstrings(in: heardText.startIndex..<heardText.endIndex, options: [.byWords, .substringNotRequired]) { _, range, _, _ in
            letterIndex += heardText.distance(from: lastIndex, to: range.upperBound)
            wordEdges.insert(letterIndex)
            lastIndex = range.upperBound
        }
        // Keep a partially recognized English name in one cue, even when only its prefix matched.
        var wordStart = Array(0...audio.count), wordEnd = wordStart
        if audio.count > 1 {
            for i in 1..<audio.count where !wordEdges.contains(i) {
                let a = characters[i-1], b = characters[i]
                if a.isASCII && a.isLetter && b.isASCII && b.isLetter && !(a.isLowercase && b.isUppercase) {
                    wordStart[i] = wordStart[i-1]
                }
            }
            for i in (1..<audio.count).reversed() where wordStart[i] < i { wordEnd[i] = wordEnd[i+1] }
        }
        var byEnd = Array(repeating: [Match](), count: audio.count + 1)
        var shortMatches: [Match] = []
        var contextualMatches: [Match] = []
        var anchors = Array(repeating: [Range<Int>](), count: clauses.count)
        // Search each complete clause anywhere, so a retake can jump back in the manuscript.
        for (index, pattern) in patterns.enumerated() where !pattern.isEmpty {
            try Task.checkCancellation()
            let matches = try candidates(for: pattern, in: audio, readings: phonetics, clause: index)
            for candidate in matches {
                let range = wordStart[candidate.range.lowerBound]..<wordEnd[candidate.range.upperBound]
                let match = Match(clauseIndex: index, range: range, weight: candidate.weight, needsContext: candidate.needsContext)
                if match.needsContext {
                    contextualMatches.append(match)
                } else if pattern.count <= 2 {
                    shortMatches.append(match)
                } else {
                    byEnd[match.range.upperBound].append(match)
                    if pattern.count >= 5 { anchors[index].append(match.range) }
                }
            }
        }
        // A more freely worded take can use a nearby, stronger match as a second
        // piece of evidence. An unrelated conversation elsewhere cannot anchor it.
        for match in contextualMatches {
            let index = match.clauseIndex
            let supported = (max(0, index - 3)...min(clauses.count - 1, index + 3)).contains { other in
                guard other != index else { return false }
                let reach = 15 + 15 * abs(other - index)
                return anchors[other].contains { anchor in
                    let gap = other < index ? match.range.lowerBound - anchor.upperBound : anchor.lowerBound - match.range.upperBound
                    return gap >= 0 && gap <= reach
                }
            }
            if supported { byEnd[match.range.upperBound].append(match) }
        }

        // A common short word needs either a complete spoken phrase or an adjacent manuscript clause.
        var starts = Array(repeating: Set<Int>(), count: audio.count + 1)
        var ends = starts
        for bucket in byEnd {
            for m in bucket {
                starts[m.range.lowerBound].insert(m.clauseIndex)
                ends[m.range.upperBound].insert(m.clauseIndex)
            }
        }
        for m in shortMatches {
            starts[m.range.lowerBound].insert(m.clauseIndex)
            ends[m.range.upperBound].insert(m.clauseIndex)
        }
        for m in shortMatches {
            let wholePhrase = natural.contains(m.range.lowerBound) && natural.contains(m.range.upperBound)
            if wholePhrase || ends[m.range.lowerBound].contains(m.clauseIndex - 1) || starts[m.range.upperBound].contains(m.clauseIndex + 1) {
                byEnd[m.range.upperBound].append(m)
            }
        }
        // Weighted interval scheduling selects disjoint spans; a clause can win more than once.
        var scores = [Double](repeating: 0, count: audio.count + 1)
        var picks = [Match?](repeating: nil, count: scores.count)
        var lastClauses = [Int?](repeating: nil, count: scores.count)
        for end in 1...audio.count {
            scores[end] = scores[end - 1]
            lastClauses[end] = lastClauses[end - 1]
            for m in byEnd[end] {
                let previous = lastClauses[m.range.lowerBound]
                let sequential = previous.map { m.clauseIndex == $0 + 1 } ?? (m.clauseIndex == 0)
                let score = scores[m.range.lowerBound] + m.weight + (sequential ? 0.0001 : 0)
                if score > scores[end] {
                    scores[end] = score
                    picks[end] = m
                    lastClauses[end] = m.clauseIndex
                }
            }
        }
        var selected: [Match] = []
        var cursor = audio.count
        while cursor > 0 {
            if let m = picks[cursor] { selected.append(m); cursor = m.range.lowerBound }
            else { cursor -= 1 }
        }
        var references = [ManuscriptClause?](repeating: nil, count: audio.count)
        var boundaries = Set<Int>()
        let transitions: Set<String> = ["然后","但是","所以","不过","因为","另外","其实","而且","那么","包括","总之","看来","看起","就是"]
        var spokenBreaks = Set<Int>()
        for i in characters.indices.dropFirst() {
            let gap = timed[i].time!.lowerBound - timed[i-1].time!.upperBound
            if gap >= 21_000 || (i + 1 < characters.count && transitions.contains(String(characters[i...i+1]))) {
                spokenBreaks.insert(i)
            }
        }
        let matches = Array(selected.reversed())
        var previousEnd = 0
        for (i, m) in matches.enumerated() {
            let clause = ManuscriptClause(index: m.clauseIndex, text: clauses[m.clauseIndex])
            // Attach short unmatched endings (fillers, homophones) to the phrase when the
            // recognizer has a natural boundary there. Never cross another matched take.
            var end = m.range.upperBound
            let nextStart = i + 1 < matches.count ? matches[i + 1].range.lowerBound : audio.count
            let limit = min(end + 9, nextStart)
            if let nearby = (end...limit).first(where: { natural.contains($0) || spokenBreaks.contains($0) }) {
                end = nearby
            } else if limit == nextStart { end = nextStart }
            let first = m.range.lowerBound
            let start = (max(previousEnd, first - 4)...first).reversed().first(where: {
                natural.contains($0) || spokenBreaks.contains($0) || ($0 == previousEnd && boundaries.contains($0))
            }) ?? first
            let span = start..<end
            previousEnd = end
            boundaries.insert(span.lowerBound); boundaries.insert(end)
            for p in span { references[p] = clause }
        }
        // Unscripted remarks often arrive without ASR punctuation. Split at audible
        // pauses and spoken transitions while leaving a matched clause together.
        var result: [SpeechAlignment.Unit] = []
        var cueStart = 0
        n = 0
        for unit in transcript.units {
            if unit.time != nil {
                let lengthy = n - cueStart >= 20 && unit.time!.lowerBound - timed[cueStart].time!.lowerBound >= 330_000
                let spokenBreak = n - cueStart >= 7 && spokenBreaks.contains(n)
                if boundaries.contains(n) || (references[n] == nil && (spokenBreak || (lengthy && wordEdges.contains(n)))) {
                    result.append(.init(character: "，", time: nil))
                    cueStart = n
                }
                result.append(.init(character: unit.character, time: unit.time, manuscript: references[n]))
                n += 1
            } else {
                // In script mode punctuation and line breaks only serve as boundaries.
                let char: Character = (unit.character.isPunctuation || unit.character.isNewline) ? "，" : unit.character
                result.append(.init(character: char, time: nil))
                if char == "，" { cueStart = n }
            }
        }
        return ManuscriptAlignment(speech: .init(units: result), matchedCount: Set(selected.map(\.clauseIndex)).count,
                                   clauseCount: clauses.count)
    }

    /// Semi-global edit distance. The first row permits free starts at every audio position.
    /// Track each best start as well as its cost, using only two rows of memory.
    private static func candidates(for pattern: [Int], in audio: [Int], readings: [Int], clause: Int) throws -> [Match] {
        let size = audio.count + 1
        var prev = [Int](repeating: 0, count: size), next = prev
        var starts = Array(0..<size), nextStarts = starts
        for (i, wanted) in pattern.enumerated() {
            if i.isMultiple(of: 32) { try Task.checkCancellation() }
            next[0] = 3 * (i + 1); nextStarts[0] = 0
            for j in audio.indices {
                let heard = audio[j]
                let substitution = wanted == heard ? 0 : (readings[wanted] == readings[heard] ? 1 : 3)
                var cost = prev[j] + substitution
                var start = starts[j]
                let omit = prev[j+1] + 3, insert = next[j] + 3
                if omit < cost { cost = omit; start = starts[j+1] }
                if insert < cost { cost = insert; start = nextStarts[j] }
                next[j+1] = cost; nextStarts[j+1] = start
            }
            swap(&prev, &next); swap(&starts, &nextStarts)
        }
        let length = pattern.count
        let directCost = length <= 3 ? 0 : (length <= 5 ? 3 : Int(Double(3 * length) * 0.43))
        let maxCost = length >= 7 ? Int(Double(3 * length) * 0.56) : directCost
        var matches: [Match] = []
        for end in 1..<size where prev[end] <= maxCost && end > starts[end] {
            if end < audio.count && prev[end+1] < prev[end] { continue }
            if end > 1 && starts[end-1] == starts[end] && prev[end-1] <= prev[end] { continue }
            let span = starts[end]..<end
            let ratio = 1 - Double(prev[end]) / Double(3 * max(length, span.count))
            let weight = Double(min(length, span.count)) * ratio * ratio
            matches.append(.init(clauseIndex: clause, range: span, weight: weight, needsContext: prev[end] > directCost || span.count * 10 < length * 7))
        }
        return matches
    }
}

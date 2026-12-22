import Foundation

extension SpeechAlignment.Caption {
    // Shorten long unpunctuated runs at spoken pauses, connectives and word boundaries.
    // Offsets in the subtitle always refer back to the original timed units.
    func readableParts() -> [Self] {
        let chars = Array(text)
        guard units.count > 1, chars.count > 18 ||
                units.last!.time.upperBound - units[0].time.lowerBound > 270_000 else { return [self] }
        var wordStarts = Set<Int>()
        var lastStart = text.startIndex
        var wordOffset = 0
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: [.byWords, .substringNotRequired]) {
            _, range, _, _ in
            wordOffset += text.distance(from: lastStart, to: range.lowerBound)
            wordStarts.insert(wordOffset)
            lastStart = range.lowerBound
        }
        let transitions = ["但是", "因为", "所以", "然后", "而且", "不过", "比如", "另外", "如果", "其实", "最后"]
        let nextOffset = units.map(\.offset) + [chars.count]
        var widths = [0]
        for c in chars { widths.append(widths.last! + (c.isASCII ? 1 : 2)) }
        func width(_ a: Int, _ b: Int) -> Int { widths[nextOffset[b]] - widths[nextOffset[a]] }
        func isInsideTerm(_ offset: Int) -> Bool {
            let left = chars[offset - 1], right = chars[offset]
            func asciiWord(_ c: Character) -> Bool { c.isASCII && (c.isLetter || c.isNumber || c == "_") }
            if asciiWord(left) && asciiWord(right) { return true }
            return left == "." && right.isNumber && offset >= 2 && chars[offset - 2].isNumber
        }
        func part(_ range: Range<Int>) -> Self {
            let base = nextOffset[range.lowerBound]
            let slice = String(chars[base..<nextOffset[range.upperBound]]).trimmingCharacters(in: .whitespaces)
            return Self(text: slice, manuscript: manuscript,
                        units: units[range].map { ($0.offset - base, $0.time, $0.spoken) })
        }
        var start = 0
        var result: [Self] = []
        while start < units.count {
            if width(start, units.count) <= 38 &&
                units.last!.time.upperBound - units[start].time.lowerBound <= 270_000 { break }
            var best: (index: Int, score: Double)?
            for i in (start + 1)..<units.count {
                let offset = nextOffset[i]
                if isInsideTerm(offset) { continue }
                let length = width(start, i)
                let seconds = EditTime.seconds(units[i - 1].time.upperBound - units[start].time.lowerBound)
                let pause = EditTime.seconds(units[i].time.lowerBound - units[i - 1].time.upperBound)
                let follows = String(chars[offset..<min(offset + 2, chars.count)])
                var score = -abs(Double(length - 28)) * 0.45 - abs(seconds - 3)
                score += min(1, max(0, pause)) * 18
                if transitions.contains(follows) { score += 12 }
                if wordStarts.contains(offset) || chars[offset - 1].isWhitespace { score += 6 }
                if length < 9 || width(i, units.count) < 8 { score -= 12 }
                if length > 38 { score -= Double(length - 38) * 2 }
                if best == nil || score > best!.score { best = (i, score) }
                if length >= 42 { break }
            }
            guard let best else { break } // One indivisible word/number.
            result.append(part(start..<best.index))
            start = best.index
        }
        result.append(part(start..<units.count))
        return result
    }

    mutating func appendCue(_ other: Self) {
        if let left = text.last, let right = other.text.first, left.isASCII, right.isASCII,
           left.isLetter, right.isLetter { text += " " }
        let offset = text.count
        text += other.text
        units += other.units.map { ($0.offset + offset, $0.time, $0.spoken) }
    }
}

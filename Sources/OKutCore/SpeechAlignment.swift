import Foundation

package enum SpeechAlignmentError: LocalizedError {
    case emptyManuscript
    case invalidAlignment
    case incompleteTimestamps
    case changedClip
    case changedTimelineAudio
    case noCompleteCaptions
    case noAudio
    case noTimelineAudio
    case audioTooShort
    case audioExportUnavailable

    package var errorDescription: String? {
        switch self {
        case .emptyManuscript: "请粘贴含正文的口播稿。"
        case .invalidAlignment: "本机识别返回了无法使用的时间信息。"
        case .incompleteTimestamps: "识别结果缺少字级时间，无法生成已对齐的字幕。"
        case .changedClip: "识别期间这段音频有改动，请选中当前片段重试。"
        case .changedTimelineAudio: "识别期间时间线的音频有改动，请重新生成口播字幕。"
        case .noCompleteCaptions: "这段音频没有识别到可生成字幕的内容。"
        case .noAudio: "这段素材里没有可识别的音频。"
        case .noTimelineAudio: "请先将带音频的素材加入时间线。"
        case .audioTooShort: "音频片段至少需要 0.1 秒。"
        case .audioExportUnavailable: "无法准备识别所需的音频。"
        }
    }
}

package struct SpeechAlignment: Sendable {
    struct Unit: Sendable {
        let character: Character
        let time: Range<Int64>?
        var manuscript: ManuscriptClause? = nil
        var display: String? = nil
        var spoken: String? = nil
    }

    struct Caption {
        var text = ""
        var manuscript: ManuscriptClause? = nil
        var units: [(offset: Int, time: Range<Int64>, spoken: String?)] = []
    }

    let units: [Unit]
    var measuredPauses: SpeechPauseMap? = nil
    static let sentenceEndings: Set<Character> = ["。", "！", "？", "!", "?", ".", "…", "‼", "⁉", "，", ",", "、", "；", ";", "：", ":", "—"]
    private static let simplifiedScript = StringTransform("Traditional-Simplified")

    package static func simplifiedChinese(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { $0.properties.isIdeographic }),
              let converted = text.applyingTransform(simplifiedScript, reverse: false) else { return text }
        // Keep the character offsets used by caption timing and by the selection grid.
        if converted.count == text.count { return converted }
        return text.map { character in
            let original = String(character)
            let mapped = original.applyingTransform(simplifiedScript, reverse: false) ?? original
            return mapped.count == 1 ? mapped : original
        }.joined()
    }

    package static func decodeLocalTranscript(_ data: Data, duration: Int64) throws -> SpeechAlignment {
        let transcript = try JSONDecoder().decode(LocalTranscript.self, from: data)
        var units: [Unit] = []
        var previousStart: Int64 = 0
        for word in transcript.words where word.type != "audio_event" {
            let spoken = word.text.filter { !$0.isPunctuation && !$0.isWhitespace }
            var times = (word.characters ?? []).filter { item in
                item.text.contains { !$0.isPunctuation && !$0.isWhitespace }
            }
            if times.isEmpty && spoken.count == 1 {
                times = [.init(text: spoken, start: word.start, end: word.end)]
            }
            guard times.map(\.text).joined().precomposedStringWithCanonicalMapping == spoken.precomposedStringWithCanonicalMapping,
                  times.count == spoken.count else { throw SpeechAlignmentError.incompleteTimestamps }
            var offsets = times.makeIterator()
            for character in word.text {
                if character.isWhitespace || character.isPunctuation {
                    units.append(Unit(character: character, time: nil))
                    continue
                }
                guard let value = offsets.next(), let start = value.start, let end = value.end,
                      start.isFinite, end.isFinite, start >= 0, end >= start,
                      end <= EditTime.seconds(duration) + 0.05 else {
                    throw SpeechAlignmentError.incompleteTimestamps
                }
                let first = min(duration, Int64((start * Double(EditTime.scale)).rounded()))
                let last = min(duration, Int64((end * Double(EditTime.scale)).rounded()))
                guard first >= previousStart else { throw SpeechAlignmentError.invalidAlignment }
                units.append(Unit(character: character, time: first..<last))
                previousStart = first
            }
        }

        // Some results only include punctuation in the full transcript.
        let spokenText = transcript.text.filter { !$0.isPunctuation && !$0.isWhitespace }
        let spokenUnits = units.filter { $0.time != nil }
        if spokenText == String(spokenUnits.map(\.character)) {
            var aligned = spokenUnits.makeIterator()
            units = transcript.text.compactMap { character in
                character.isWhitespace || character.isPunctuation
                    ? Unit(character: character, time: nil) : aligned.next()
            }
        }
        let pauses = try transcript.quietSamplesAt16k.map { try SpeechPauseMap(samplesAt16k: $0, duration: duration) }
        return SpeechAlignment(units: units, measuredPauses: pauses)
    }

    func captions(readable: Bool = false) -> [Caption] {
        var result: [Caption] = []
        var caption = Caption()
        var pendingSpace = false
        for (index, unit) in units.enumerated() {
            let character = unit.character
            if let time = unit.time {
                if let previous = caption.units.last,
                   time.lowerBound - previous.time.upperBound >= 42_000,
                   unit.manuscript == nil || unit.manuscript != caption.manuscript || time.lowerBound - previous.time.upperBound >= 120_000 {
                    result.append(caption)
                    caption = Caption()
                    pendingSpace = false
                }
                if pendingSpace { caption.text.append(" ") }
                caption.manuscript = unit.manuscript
                caption.units.append((caption.text.count, time, unit.spoken))
                caption.text += unit.display ?? String(character)
                pendingSpace = false
            } else if isDecimalPoint(at: index) {
                caption.text.append(character)
                pendingSpace = false
            } else if Self.sentenceEndings.contains(character) {
                if !caption.units.isEmpty { result.append(caption) }
                caption = Caption()
                pendingSpace = false
            } else if !caption.units.isEmpty {
                pendingSpace = pendingSpace || character.isWhitespace
            }
        }
        if !caption.units.isEmpty { result.append(caption) }
        for index in result.indices {
            result[index].text = Self.simplifiedChinese(result[index].text)
        }
        return readable ? result.flatMap { $0.readableParts() } : result
    }

    private func isDecimalPoint(at index: Int) -> Bool {
        units[index].character == "." && index > 0 && index + 1 < units.count
            && units[index - 1].character.isNumber && units[index + 1].character.isNumber
    }

    private struct LocalTranscript: Decodable {
        struct Word: Decodable {
            let text: String
            let type: String
            let start: Double?
            let end: Double?
            let characters: [Timing]?
        }

        struct Timing: Decodable {
            let text: String
            let start: Double?
            let end: Double?
        }

        let text: String
        let words: [Word]
        let quietSamplesAt16k: [[Int]]?
    }
}

struct CaptionTiming: Codable, Hashable {
    struct Unit: Codable, Hashable {
        let characterOffset: Int
        var display: String? = nil
        let spoken: String?
        let sourceStart: Int64
        let sourceEnd: Int64
        var start: Int64
        var end: Int64
    }

    let text: String
    let audioMediaID: UUID?
    let audioClipID: UUID?
    var manuscript: ManuscriptClause? = nil
    let estimated: Bool?
    private(set) var units: [Unit]

    func displayText(at index: Int, characters: [Character]) -> String {
        let unit = units[index]
        if let display = unit.display { return display }
        let first = unit.characterOffset
        let next = index + 1 < units.count ? units[index + 1].characterOffset : characters.count
        guard characters.indices.contains(first), next > first, next <= characters.count else { return "" }
        return String(characters[first..<next]).trimmingCharacters(in: .whitespaces)
    }

    mutating func shiftLocalTimes(by offset: Int64) {
        for i in units.indices {
            units[i].start += offset
            units[i].end += offset
        }
    }

    func simplifiedChinese() -> Self {
        let converted = units.map { unit in
            var updated = unit
            updated.display = unit.display.map(SpeechAlignment.simplifiedChinese)
            return updated
        }
        return Self(text: SpeechAlignment.simplifiedChinese(text), audioMediaID: audioMediaID, audioClipID: audioClipID,
                    manuscript: manuscript, estimated: estimated, units: converted)
    }

    func sliced(to range: Range<Int64>, audioClips: [UUID: UUID]) -> Self {
        let characters = Array(text)
        let kept = units.enumerated().compactMap { index, unit -> Unit? in
            guard unit.end > range.lowerBound && unit.start < range.upperBound else { return nil }
            return Unit(characterOffset: unit.characterOffset, display: displayText(at: index, characters: characters), spoken: unit.spoken,
                        sourceStart: unit.sourceStart, sourceEnd: unit.sourceEnd,
                        start: unit.start - range.lowerBound, end: unit.end - range.lowerBound)
        }
        return Self(text: text, audioMediaID: audioMediaID, audioClipID: audioClipID.flatMap { audioClips[$0] },
                    manuscript: manuscript, estimated: estimated, units: kept)
    }
}

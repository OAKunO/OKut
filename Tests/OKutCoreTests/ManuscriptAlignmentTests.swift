import XCTest
@testable import OKutCore

final class ManuscriptAlignmentTests: XCTestCase {
    private func heard(_ text: String) -> SpeechAlignment {
        var n: Int64 = 0
        return SpeechAlignment(units: text.map { ch in
            if ch.isPunctuation || ch.isWhitespace { return .init(character: ch, time: nil) }
            defer { n += 6000 }
            return .init(character: ch, time: n..<(n + 5500))
        })
    }

    func testMarkdownManuscriptKeepsWordsAndLineBoundaries() throws {
        let script = """
        ## 今天录一段
        第一句先介绍 **OKut**。
        第二句用 [产品名](https://example.invalid/path) 和 `快捷键`。

        > 第三句保留原话。
        1. [x] 第四句。
        2. 第五句。

        ---
        ![示意图片](cover.png)
        <!-- 写给剪辑的备注 -->
        """
        XCTAssertEqual(ManuscriptAlignment.spokenText(from: script), """
        今天录一段
        第一句先介绍 OKut。
        第二句用 产品名 和 快捷键。
        第三句保留原话。
        第四句。
        第五句。
        """)
        let result = try ManuscriptAlignment.match(heard("第三句保留原话第四句"), manuscript: script)
        XCTAssertEqual(result.clauseCount, 6)
        XCTAssertEqual(result.speech.captions().compactMap { $0.manuscript?.index }, [3, 4])
    }

    func testPlainAndFencedManuscriptKeepExistingLineBreaks() {
        let text = "2.5X 预览。\n我说的是第二行\n\n最后一段"
        let expected = ["2", "5X 预览", "我说的是第二行", "最后一段"]
        XCTAssertEqual(ManuscriptAlignment.clauses(in: text), expected)
        XCTAssertEqual(ManuscriptAlignment.clauses(in: "```text\n\(text)\n```"), expected)
        XCTAssertTrue(ManuscriptAlignment.clauses(in: "---\n\n![示意](test.png)").isEmpty)
    }

    func testCommaWithoutASRPunctuationAndRetakes() throws {
        let raw = heard("自我介绍一下我是一名新生自我介绍一下我是一名新生")
        let result = try ManuscriptAlignment.match(raw, manuscript: "自我介绍一下，我是一名新生。没有念出来的长句。")
        let captions = result.speech.captions()
        XCTAssertEqual(captions.map(\.text), ["自我介绍一下","我是一名新生","自我介绍一下","我是一名新生"])
        XCTAssertEqual(result.matchedCount, 2)
        XCTAssertEqual(captions.compactMap { $0.manuscript?.index }, [0,1,0,1])
        XCTAssertEqual(raw.units.compactMap(\.time), result.speech.units.compactMap(\.time))
    }

    func testFullTextPastSeveralThousandCharactersAndImprovisedChanges() throws {
        let guide = (0..<350).map { "补充章节\($0)尚未开始。" }.joined()
            + "第一天特别高兴，后来我们决定去上海。今天就讲到这里。"
        let raw = heard("第一天特别开心，后来我们决定去杭州。我又加了一句！今天就讲到这里。")
        let result = try ManuscriptAlignment.match(raw, manuscript: guide)
        let captions = result.speech.captions()
        XCTAssertEqual(captions.map(\.text).joined(),"第一天特别开心后来我们决定去杭州我又加了一句今天就讲到这里")
        XCTAssertEqual(captions.last?.manuscript?.index, 352)
        XCTAssertFalse(captions.contains { $0.text.contains("上海") || $0.text.contains("尚未开始") })
        XCTAssertEqual(raw.units.compactMap(\.time), result.speech.units.compactMap(\.time))
    }

    func testRepeatedClausesInManuscriptUseContext() throws {
        let raw = heard("第一次开始我们出发然后到山顶我们出发")
        let result = try ManuscriptAlignment.match(raw, manuscript: "第一次开始，我们出发，然后到山顶，我们出发。")
        XCTAssertEqual(result.speech.captions().compactMap { $0.manuscript?.index }, [0, 1, 2, 3])
    }

    func testShortAdjacentClausesAndSingleFrameTiming() throws {
        let aud = SpeechAlignment(units: [
            .init(character: "你", time: 12_100..<12_200), .init(character: "好", time: 12_200..<12_300),
            .init(character: "再", time: 12_300..<12_400), .init(character: "见", time: 12_400..<12_500)
        ])
        let matched = try ManuscriptAlignment.match(aud, manuscript: "你好，再见。")
        var draft = Draft()
        _ = draft.append(Media(url: URL(fileURLWithPath: "/tmp/speech.wav"), start: 0,
                               duration: 120_000, canvas: .standard, hasAudio: true, kind: .audio))
        let clip = try XCTUnwrap(draft.audioTracks.first?.placements.first)
        _ = try draft.addSpeechCaptions(matched.speech, to: clip)
        let cues = draft.tracks[0].placements
        XCTAssertEqual(cues.compactMap { $0.clip.textStyle?.content }, ["你好", "再见"])
        XCTAssertEqual(cues.flatMap { $0.clip.textStyle?.captionTiming?.units ?? [] }.count, 4)
        XCTAssertTrue(zip(cues, cues.dropFirst()).allSatisfy { $0.end <= $1.position })
    }

    func testBriefPauseWithinOneMatchedClauseKeepsItEditableAsOneCue() throws {
        let text = "我今天刚开学"
        let units = text.enumerated().map { index, ch in
            let tick = Int64(index * 5000 + (index >= 3 ? 50000 : 0))
            return SpeechAlignment.Unit(character: ch, time: tick..<(tick + 5000))
        }
        let matched = try ManuscriptAlignment.match(.init(units: units), manuscript: text)
        XCTAssertEqual(matched.speech.captions().map(\.text), [text])
    }

    func testLooselyMatchingWordsNeedARecordedNeighbour() throws {
        let script = "我们开始录音，甲乙丙丁戊己庚辛壬癸。"
        let version = "甲乙山水戊己江河川癸"
        let near = try ManuscriptAlignment.match(heard("我们开始录音，" + version), manuscript: script)
        XCTAssertEqual(near.matchedCount, 2)
        XCTAssertEqual(near.speech.captions().map(\.text).joined(), "我们开始录音" + version)
        let alone = try ManuscriptAlignment.match(heard(version), manuscript: script)
        XCTAssertEqual(alone.matchedCount, 0)
    }

    func testUnscriptedSpokenTransitionCanSplitEvenWithoutRecognizedPunctuation() throws {
        let result = try ManuscriptAlignment.match(heard("我临时想到个问题但是还没有答案"), manuscript: "数据库正在迁移。")
        XCTAssertEqual(result.speech.captions().map(\.text), ["我临时想到个问题", "但是还没有答案"])
    }

    func testPartialEnglishNameNeverSplitsInsideTheRecognizedWord() throws {
        let result = try ManuscriptAlignment.match(heard("今天介绍一下Revolve这就是软件的名字"), manuscript: "今天介绍一下ReVo，这就是软件的名字。")
        let captions = result.speech.captions().map(\.text)
        XCTAssertTrue(captions.contains { $0.contains("Revolve") })
        XCTAssertEqual(captions.joined(), "今天介绍一下Revolve这就是软件的名字")
    }

    func testPunctuationOnlyAndUnrelatedScript() throws {
        XCTAssertThrowsError(try ManuscriptAlignment.match(heard("你好"), manuscript: "。，\n"))
        let result = try ManuscriptAlignment.match(heard("天色不错，我们出门。"), manuscript: "数据库正在迁移。")
        XCTAssertEqual(result.matchedCount,0)
        XCTAssertEqual(result.speech.captions().map(\.text),["天色不错","我们出门"])
    }
}

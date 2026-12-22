import XCTest
@testable import OKutCore

final class SpeechPauseEditingTests: XCTestCase {
    private let source = Media(url: URL(fileURLWithPath: "/tmp/speech-pause.mov"), start: 0,
                               duration: 380_000, canvas: .standard, hasAudio: true)

    func testQuietGapsAreCutOnBothInputTypesWithoutLosingUntranscribedSoundsOrWords() throws {
        for mix in [false, true] {
            var draft = Draft()
            let video = draft.append(source)
            var session = try mix ? SpeechCutSession(input: .timeline(draft.speechCutTimeline))
                : SpeechCutSession(source: XCTUnwrap(draft.speechCutSource(for: video)))
            try session.receive(.init(units: [.init(character: "甲", time: 10_000..<20_000),
                                              .init(character: "乙", time: 210_000..<220_000),
                                              .init(character: "，", time: nil),
                                              .init(character: "丙", time: 236_000..<248_000)]))
            session.selected = [0, 1, 2]
            session.pauseMap = SpeechPauseMap(quiet: [23_000..<90_000, 108_000..<205_000])
            let before = draft.audioTracks
            _ = try draft.updateSpeechCutCaptions(session)
            XCTAssertEqual(draft.audioTracks, before)
            session = try XCTUnwrap(draft.speechCut)
            _ = try draft.applySpeechCut(session)
            let audio = draft.audioTracks[0].placements
            XCTAssertEqual(audio.count, 3)
            let middle = audio[1]
            XCTAssertLessThan(middle.clip.start, 90_000)
            XCTAssertGreaterThan(middle.clip.start + middle.clip.duration, 108_000)
            XCTAssertEqual(audio.map(\.end).dropLast().map { $0 }, audio.dropFirst().map(\.position))
            XCTAssertEqual(draft.tracks.first { $0.kind == .video }?.placements.map(\.position), audio.map(\.position))
            let titles = draft.tracks.first { $0.kind == .text }!.placements
            XCTAssertEqual(titles.compactMap { $0.clip.textStyle?.content }.joined(), "甲乙丙")
            let wordTimes = titles.flatMap { title in
                title.clip.textStyle?.captionTiming?.units.map { (title.position + $0.start)..<(title.position + $0.end) } ?? []
            }
            XCTAssertEqual(wordTimes.count, 3)
            guard wordTimes.count == 3, titles.count >= 2 else { return XCTFail("Missing timed captions") }
            XCTAssertTrue(wordTimes.allSatisfy { !$0.overlaps(middle.position..<middle.end) })
            let midpoint = (wordTimes[0].upperBound + wordTimes[1].lowerBound) / 2
            let cut = abs(middle.position - midpoint) <= abs(middle.end - midpoint) ? middle.position : middle.end
            XCTAssertEqual(titles[0].end, cut)
            XCTAssertEqual(titles[1].position, cut)
            XCTAssertEqual(titles.flatMap { $0.clip.textStyle?.captionTiming?.units.map(\.sourceStart) ?? [] },
                           [10_000, 210_000, 236_000])
            XCTAssertEqual(session.keptDuration(grid: draft.frameGrid), audio.last!.end)
        }
    }

    func testWaveformRequiresSustainedQuietAndMapsTrimmedDoubleSpeedAudio() throws {
        let media = Media(url: nil, start: 30_000, duration: 360_000, canvas: .standard, hasAudio: true)
        var peaks = Array(repeating: Float(0.5), count: 360)
        for i in 90..<240 { peaks[i] = 0.002 }
        peaks[160] = 0.055 // one brief, low-level tick amid room noise
        let wave = AudioWaveform(peaks: peaks, meanSquares: peaks.map { Double($0) * Double($0) })
        let map = try SpeechPauseMap.analyze(wave, duration: 150_000, media: media) { media.start + 30_000 + 2 * $0 }
        let grid = Canvas.standard.frameGrid
        let pieces = map.audiblePieces(in: 0..<150_000, origin: 0, grid: grid)
        XCTAssertEqual(pieces.count, 2)
        XCTAssertTrue(pieces.contains { $0.contains(30_000) })
        XCTAssertTrue(pieces.contains { $0.contains(105_000) })
        XCTAssertFalse(pieces.contains { $0.contains(70_000) })
        XCTAssertEqual(map.audiblePieces(in: 140_000..<150_000, origin: 0, grid: grid), [140_000..<150_000])
        let foreground = try SpeechPauseMap.analyze(AudioWaveform(peaks: Array(repeating: 0.1, count: 360), meanSquares: Array(repeating: 0.01, count: 360)),
                                                   duration: media.duration, media: media) { media.start + $0 }
        XCTAssertEqual(foreground.audiblePieces(in: 1_000..<350_000, origin: 0, grid: grid), [1_000..<350_000])
    }

    func testBriefNoiseDoesNotLeaveAnEmptyClipWithHandlesOnBothSides() throws {
        // Identical tall waveform peaks can come from clicks or from spoken syllables.
        // Only the second gap has sustained sound in the sampled PCM.
        let media = Media(url: nil, start: 0, duration: 360_000, canvas: .standard, hasAudio: true)
        var levels = Array(repeating: 0.14, count: 300)
        for i in 50..<130 { levels[i] = 0.001 }
        for i in 160..<260 { levels[i] = 0.001 }
        levels[72] = 0.04
        levels[96] = 0.025
        levels[97] = 0.025
        for i in 200..<212 { levels[i] = 0.025 }
        let peaks = Array(repeating: Float(0.8), count: levels.count)
        let wave = AudioWaveform(peaks: peaks, meanSquares: levels.map { $0 * $0 })
        let map = try SpeechPauseMap.analyze(wave, duration: media.duration, media: media) { $0 }
        let grid = Canvas.standard.frameGrid
        XCTAssertTrue(map.audiblePieces(in: 60_000..<156_000, origin: 0, grid: grid).isEmpty)
        let remaining = map.audiblePieces(in: 192_000..<312_000, origin: 0, grid: grid)
        XCTAssertEqual(remaining.count, 1)
        let sound = try XCTUnwrap(remaining.first)
        XCTAssertLessThanOrEqual(sound.lowerBound, 240_000)
        XCTAssertGreaterThanOrEqual(sound.upperBound, 254_400)
        XCTAssertLessThanOrEqual(sound.count, 23_000)
    }

    func testPauseInsideAnOverlongCellProjectsEachSelectedWordOnlyOnce() throws {
        var draft = Draft()
        let id = draft.append(source)
        var session = SpeechCutSession(source: try XCTUnwrap(draft.speechCutSource(for: id)))
        try session.receive(.init(units: [.init(character: "甲", time: 0..<90_000),
                                          .init(character: "乙", time: 90_000..<102_000)]))
        session.selected = [0, 1]
        session.pauseMap = .init(quiet: [24_000..<86_000, 118_000..<source.duration])
        let spans = session.spans(grid: draft.frameGrid)
        XCTAssertEqual(spans.count, 2)
        XCTAssertEqual(spans.flatMap(\.units).map(\.character), ["甲", "乙"])
        XCTAssertEqual(spans.map(\.range), session.spans(grid: draft.frameGrid, withUnits: false).map(\.range))
        for span in spans {
            for time in span.units.compactMap(\.time) {
                XCTAssertGreaterThanOrEqual(time.lowerBound, 0)
                XCTAssertLessThanOrEqual(time.upperBound, Int64(span.range.count))
            }
        }
        let last = try XCTUnwrap(spans.last)
        XCTAssertTrue(last.range.contains(117_999))
    }

    func testOldPauseCacheRefreshKeepsTheRecognizedAndSelectedWords() throws {
        var draft = Draft()
        let video = draft.append(source)
        var session = SpeechCutSession(source: try XCTUnwrap(draft.speechCutSource(for: video)))
        try session.receive(.init(units: [.init(character: "甲", time: 20_000..<40_000),
                                          .init(character: "乙", time: 200_000..<220_000)]))
        session.selected = [0, 1]
        let legacy = Data(#"{"quiet":[[50000,190000]]}"#.utf8)
        session.pauseMap = try JSONDecoder().decode(SpeechPauseMap.self, from: legacy)
        let restored = try JSONDecoder().decode(SpeechCutSession.self, from: JSONEncoder().encode(session))
        XCTAssertTrue(restored.currentRecognition)
        XCTAssertFalse(restored.hasCurrentPauseMap)
        XCTAssertEqual(restored.selected, session.selected)
        XCTAssertEqual(restored.phrases, session.phrases)
        session.pauseMap = .init(quiet: [50_000..<190_000])
        let updated = try JSONDecoder().decode(SpeechCutSession.self, from: JSONEncoder().encode(session))
        XCTAssertTrue(updated.hasCurrentPauseMap)
        XCTAssertLessThan(updated.keptDuration(grid: draft.frameGrid), restored.keptDuration(grid: draft.frameGrid))
    }

    func testLinkedTailUsesMediaGapEvenWhenFollowingCaptionsAreCloser() throws {
        for mix in [false, true] {
            var base = Draft()
            let video = base.append(source)
            var session = try mix ? SpeechCutSession(input: .timeline(base.speechCutTimeline))
                : SpeechCutSession(source: XCTUnwrap(base.speechCutSource(for: video)))
            try session.receive(.init(units: [.init(character: "甲", time: 20_000..<60_000),
                                              .init(character: "删", time: 62_000..<90_000),
                                              .init(character: "乙", time: 120_000..<180_000)]))
            session.selected = [0, 2]
            _ = try base.applySpeechCut(session)
            let frame = base.frameGrid.frameTicks
            let picture = try XCTUnwrap(base.tracks.first { $0.kind == .video }).placements
            let audio = base.audioTracks[0].placements
            let titles = try XCTUnwrap(base.tracks.first { $0.kind == .text }).placements
            XCTAssertEqual(picture.count, 2)
            XCTAssertEqual(titles.count, 2)
            let cut = audio[0].end
            XCTAssertEqual(titles[0].end, cut)
            XCTAssertEqual(titles[1].position, cut)
            for id in [picture[1].id, audio[1].id] {
                _ = try XCTUnwrap(base.move(id, to: cut + 8 * frame))
            }
            for captionGap: Int64 in [0, 2] {
                var original = base
                if captionGap > 0 { _ = try XCTUnwrap(original.move(titles[1].id, to: cut + captionGap * frame)) }
                for (anchor, frames) in [(picture[0].id, Int64(5)), (audio[0].id, 8), (audio[0].id, 11)] {
                    var draft = original
                    let ids = draft.alignedCounterparts(for: [anchor]).union([anchor])
                    XCTAssertEqual(ids, [picture[0].id, audio[0].id])
                    let gesture = TimelineBoundaryGesture.extendTail(anchor: anchor, selected: ids, linked: true)
                    let plan = try XCTUnwrap(draft.boundaryEdit(for: gesture))
                    XCTAssertTrue(draft.editBoundary(gesture, offset: frames * frame))
                    let moved = Dictionary(uniqueKeysWithValues: draft.placements.map { ($0.id, $0) })
                    let applied = min(frames, 8) * frame
                    for clip in [picture[0], audio[0]] { XCTAssertEqual(moved[clip.id]?.end, cut + applied) }
                    for clip in [picture[1], audio[1]] { XCTAssertEqual(moved[clip.id]?.position, cut + 8 * frame) }
                    XCTAssertEqual(moved[titles[0].id]?.end, cut + captionGap * frame)
                    XCTAssertEqual(moved[titles[1].id]?.position, cut + captionGap * frame)
                    for clip in original.placements {
                        let after = try XCTUnwrap(moved[clip.id])
                        XCTAssertEqual(plan.bounds(of: clip, offset: applied) ?? (clip.position..<clip.end),
                                       after.position..<after.end)
                    }
                }
            }
        }
    }

    func testLinkedTailFollowsAudioOnceAndCanRecoverAnAlreadyMissedExtension() throws {
        for mix in [false, true] {
            var draft = Draft()
            let video = draft.append(source)
            var session = try mix ? SpeechCutSession(input: .timeline(draft.speechCutTimeline))
                : SpeechCutSession(source: XCTUnwrap(draft.speechCutSource(for: video)))
            try session.receive(.init(units: [.init(character: "前", time: 20_000..<40_000),
                                              .init(character: "，", time: nil),
                                              .init(character: "句", time: 40_000..<60_000),
                                              .init(character: "删", time: 62_000..<90_000),
                                              .init(character: "后", time: 120_000..<180_000)]))
            session.selected = [0, 1, 3]
            _ = try draft.applySpeechCut(session)
            let audio = draft.audioTracks[0].placements[0]
            let picture = draft.tracks.first { $0.kind == .video }!.placements[0]
            let titles = draft.tracks.first { $0.kind == .text }!.placements
            XCTAssertEqual(titles.count, 3)
            let ids: Set<UUID> = [audio.id, picture.id]
            func gesture(_ linked: Bool) -> TimelineBoundaryGesture {
                .extendTail(anchor: picture.id, selected: ids, linked: linked)
            }
            let delta = 4 * draft.frameGrid.frameTicks
            let normal = try XCTUnwrap(draft.boundaryEdit(for: gesture(true)))
            XCTAssertEqual(normal.bounds(of: titles[1], offset: delta), titles[1].position..<(audio.end + delta))
            XCTAssertNil(normal.bounds(of: titles[0], offset: delta))
            XCTAssertNil(draft.boundaryEdit(for: gesture(false))?.bounds(of: titles[1], offset: delta))
            XCTAssertTrue(draft.editBoundary(gesture(true), offset: delta))
            let moved = draft.tracks.first { $0.kind == .text }!.placements
            XCTAssertEqual(moved[0], titles[0])
            XCTAssertEqual(moved[1].end, audio.end + delta)
            XCTAssertEqual(moved[1].clip.textStyle?.captionTiming, titles[1].clip.textStyle?.captionTiming)
            XCTAssertEqual(moved[2].position, titles[2].position + delta)

            // Reproduce a draft saved by the old version with only the terminal title left behind.
            let old = try XCTUnwrap(draft.trim(moved[1].id, edge: .trailing, to: titles[1].end))
            XCTAssertEqual(old.end, titles[1].end)
            let recovered = try XCTUnwrap(draft.boundaryEdit(for: gesture(true)))
            XCTAssertEqual(recovered.bounds(of: old, offset: delta), old.position..<(audio.end + 2 * delta))
            XCTAssertTrue(draft.editBoundary(gesture(true), offset: delta))
            XCTAssertEqual(draft.tracks.first { $0.kind == .text }?.placements[1].end, audio.end + 2 * delta)
        }
    }
}

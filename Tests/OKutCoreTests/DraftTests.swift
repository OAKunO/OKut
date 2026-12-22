import XCTest
import OKutCore

final class DraftTests: XCTestCase {
    func testAIPlaceholdersReuseGapsAndStayInSyncAcrossEdits() throws {
        var draft = Draft()
        let step: Int64 = 1001
        let source = Media(url: nil, start: 0, duration: 100 * step,
                           canvas: Canvas(width: 320, height: 180, frameTicks: step), hasAudio: true)
        let main = draft.append(source)
        let originalMain = draft.track(for: main)
        let originalAudio = draft.audioTracks
        let title = draft.addText(at: 0)
        let first = draft.addAIVideoSegment()
        try draft.setAIFrame(10, at: .start, for: first)
        XCTAssertNil(draft.track(for: first))
        try draft.setAIFrame(19, at: .end, for: first)
        let lane = try XCTUnwrap(draft.track(for: first))
        let item = try XCTUnwrap(lane.placements.first)
        let placeholder = try XCTUnwrap(draft.media.first { $0.id == item.clip.mediaID })
        XCTAssertEqual(placeholder.kind, .aiPlaceholder)
        XCTAssertEqual(placeholder.fileName, "AI片段一")
        XCTAssertEqual(item.position, 10 * step)
        XCTAssertEqual(item.end, 20 * step)
        let next = draft.addAIVideoSegment()
        try draft.setAIFrame(20, at: .end, for: next)
        try draft.setAIFrame(20, at: .start, for: next)
        XCTAssertEqual(draft.track(for: next)?.id, lane.id)
        try draft.setAIFrame(19, at: .start, for: next)
        let higher = try XCTUnwrap(draft.track(for: next))
        XCTAssertEqual(draft.tracks.map(\.id), [draft.track(for: title.id)!.id, higher.id, lane.id, originalMain!.id])
        XCTAssertEqual(draft.media.filter { $0.kind == .aiPlaceholder }.count, 2)
        XCTAssertNotNil(draft.move(next, to: 30 * step))
        XCTAssertEqual(draft.aiVideoSegments.last?.startFrame, 30)
        XCTAssertEqual(draft.aiVideoSegments.last?.endFrame, 31)
        XCTAssertNotNil(draft.trim(next, edge: .trailing, to: 35 * step))
        XCTAssertEqual(draft.aiVideoSegments.last?.endFrame, 34)
        try draft.setAIFrame(nil, at: .end, for: next)
        XCTAssertNil(draft.track(for: next))
        XCTAssertEqual(draft.aiVideoSegments.last?.startFrame, 30)
        XCTAssertNil(draft.aiVideoSegments.last?.endFrame)
        draft.remove(first)
        XCTAssertEqual(draft.aiVideoSegments.map(\.id), [next])
        XCTAssertFalse(draft.media.contains { $0.kind == .aiPlaceholder })
        XCTAssertEqual(draft.track(for: main), originalMain)
        XCTAssertEqual(draft.audioTracks, originalAudio)
    }

    func testLegacyAIFrameRangePlacesOnceAndFillUsesLayerAboveSelectedVideo() throws {
        let id = UUID()
        let old = Data("""
        {"name":"旧草稿","media":[],"clips":[],"aiVideoSegments":[{"id":"\(id.uuidString)","number":2,"startFrame":3,"endFrame":3}]}
        """.utf8)
        var draft = try JSONDecoder().decode(Draft.self, from: old)
        let restored = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        XCTAssertEqual(restored.tracks, draft.tracks)
        XCTAssertEqual(restored.aiVideoSegments.map(\.id), [id])
        XCTAssertEqual(restored.placements.first?.clip.duration, draft.frameGrid.frameTicks)
        let primary = try XCTUnwrap(draft.tracks.first(where: \.isPrimary))
        let film = Media(url: nil, start: 0, duration: 120_000, canvas: .standard, hasAudio: false)
        let overlay = try XCTUnwrap(draft.insert([film], at: TimelineDrop(destination: .newTrack(before: draft.tracks[0].id), position: 60_000)))
        let new = draft.addAIVideoSegment()
        XCTAssertTrue(draft.fillAIFrames(for: new, from: [overlay.id]))
        XCTAssertEqual(draft.tracks.first?.placements.map(\.id), [new])
        XCTAssertEqual(draft.tracks.last?.id, primary.id)
        XCTAssertEqual(draft.placements.first { $0.id == new }?.position, overlay.position)
        XCTAssertEqual(draft.placements.first { $0.id == new }?.end, overlay.end)
    }

    func testFillAIFramesUsesOnlyOneSelectedTimelineVideoAndIncludesItsLastFrame() throws {
        var draft = Draft()
        let canvas = Canvas(width: 320, height: 180, frameTicks: 1001)
        let source = Media(url: nil, start: 8_008, duration: 10_010, canvas: canvas, hasAudio: true)
        let first = draft.append(source)
        let second = draft.append(source)
        let still = draft.append(Media(url: nil, start: 0, duration: 1001, canvas: canvas, hasAudio: false, kind: .image))
        let id = draft.addAIVideoSegment()
        let audio = try XCTUnwrap(draft.alignedCounterparts(for: [second]).first)
        XCTAssertNil(draft.selectedVideoFrameRange([]))
        XCTAssertNil(draft.selectedVideoFrameRange([audio, still]))
        XCTAssertNil(draft.selectedVideoFrameRange([first, second]))
        XCTAssertTrue(draft.fillAIFrames(for: id, from: [first]))
        XCTAssertTrue(draft.fillAIFrames(for: id, from: [second, audio]))
        XCTAssertEqual(draft.aiVideoSegments.first?.startFrame, 10)
        XCTAssertEqual(draft.aiVideoSegments.first?.endFrame, 19)
        XCTAssertFalse(draft.fillAIFrames(for: id, from: [second]))
    }

    func testAIFrameRangeSupportsLegacySegmentsAndInclusiveLastFrame() throws {
        let id = UUID()
        let old = Data("""
        {"name":"旧草稿","media":[],"clips":[],"aiVideoSegments":[{"id":"\(id.uuidString)","number":1}]}
        """.utf8)
        var draft = try JSONDecoder().decode(Draft.self, from: old)
        XCTAssertNil(draft.aiVideoSegments.first?.startFrame)
        let canvas = Canvas(width: 320, height: 180, frameTicks: 1001)
        _ = draft.append(Media(url: nil, start: 0, duration: 2085 * 1001, canvas: canvas, hasAudio: false))
        try draft.setAIFrame(2084, at: .end, for: id)
        try draft.setAIFrame(2084, at: .start, for: id)
        XCTAssertThrowsError(try draft.setAIFrame(2085, at: .end, for: id))
        XCTAssertThrowsError(try draft.setAIFrame(20, at: .end, for: id))
        XCTAssertThrowsError(try draft.setAIFrame(-1, at: .start, for: id))
        let saved = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        XCTAssertEqual(saved.aiVideoSegments.first?.startFrame, 2084)
        XCTAssertEqual(saved.aiVideoSegments.first?.endFrame, 2084)
        try draft.setAIFrame(nil, at: .start, for: id)
        XCTAssertNil(draft.aiVideoSegments.first?.startFrame)
    }

    func testAIVideoListRoundTripsIndependentlyOfTimeline() throws {
        let legacy = Data(#"{"name":"草稿","media":[],"clips":[]}"#.utf8)
        var draft = try JSONDecoder().decode(Draft.self, from: legacy)
        XCTAssertTrue(draft.aiVideoSegments.isEmpty)
        draft.addAIVideoSegment()
        draft.addAIVideoSegment()
        let second = draft.aiVideoSegments[1]
        draft.removeAIVideoSegment(draft.aiVideoSegments[0].id)
        draft.addAIVideoSegment()
        let restored = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        XCTAssertEqual(restored.aiVideoSegments, draft.aiVideoSegments)
        XCTAssertEqual(restored.aiVideoSegments.first, second)
        XCTAssertEqual(restored.aiVideoSegments.map(\.number), [2, 3])
        XCTAssertTrue(restored.placements.isEmpty)
    }

    func testFractionalFrameRateUsesOneSharedGridForCursorAndEnd() {
        let grid = Canvas(width: 1920, height: 1080, frameTicks: 1001).frameGrid
        XCTAssertEqual(grid.cursor(at: 500, duration: 60_000), 0)
        XCTAssertEqual(grid.cursor(at: 501, duration: 60_000), 1001)
        XCTAssertEqual(grid.cursor(at: 1300, duration: 60_000), 1001)
        XCTAssertEqual(grid.cursor(at: 59_999, duration: 60_000), 60_060)
        XCTAssertEqual(grid.cursor(at: 90_000, duration: 60_000), 60_060)
        XCTAssertEqual(grid.lastFrame(of: 60_000), 59_059)
        XCTAssertEqual(grid.lastFrame(of: 60_060), 59_059)
    }

    func testAppendBatchAndCollisionStayOnGridWithoutTrimmingSource() throws {
        let media = Media(url: URL(fileURLWithPath: "/tmp/fractional.mov"), start: 130,
                          duration: 150_337, canvas: .standard, hasAudio: false)
        var draft = Draft()
        let first = draft.append(media)
        let main = draft.tracks[0].id
        let drop = TimelineDrop(destination: .track(main), position: 0)
        let last = try XCTUnwrap(draft.insert([media, media], at: drop))
        XCTAssertEqual(draft.placements.map(\.position), [0, 152_000, 304_000])
        XCTAssertEqual(draft.placements.map(\.clip.duration), [150_337, 150_337, 150_337])
        XCTAssertEqual(draft.placements.map(\.clip.start), [130, 130, 130])
        XCTAssertEqual(draft.movePlacement(for: first, to: 154_000)?.position, 456_000)
        XCTAssertEqual(last.position, 304_000)
        draft.remove(first)
        XCTAssertEqual(draft.placements.map(\.position), [0, 152_000])
    }

    func testSnapHoldsThroughPointerJitterAndReleasesFartherAway() throws {
        let media = Media(url: URL(fileURLWithPath: "/tmp/snap.mov"), start: 0,
                          duration: 120_000, canvas: .standard, hasAudio: false)
        var draft = Draft()
        let clip = draft.append(media)
        let settings = TimelineSnapping(playhead: 60_000, rulerStep: 60_000, tolerance: 5_000)
        let snapped = try XCTUnwrap(draft.movePlacement(for: clip, to: 64_000, snapping: settings))
        XCTAssertEqual(snapped.position, 60_000)
        XCTAssertEqual(snapped.guide, 60_000)
        let holding = TimelineSnapping(playhead: 60_000, rulerStep: 60_000, tolerance: 5_000,
                                       held: snapped, releaseTolerance: 9_000)
        for requested: Int64 in [65_100, 64_900, 68_800] {
            XCTAssertEqual(draft.movePlacement(for: clip, to: requested, snapping: holding), snapped)
        }
        let released = try XCTUnwrap(draft.movePlacement(for: clip, to: 71_000, snapping: holding))
        XCTAssertNil(released.guide)
        XCTAssertEqual(released.position, 72_000)
        XCTAssertEqual(draft.move(clip, to: 67_000, snapping: holding)?.position, snapped.position)
    }

    func testDragSnapsToFramesAtTheStartAndEndOfClipsBelow() throws {
        let main = Media(url: URL(fileURLWithPath: "/tmp/main.mov"), start: 0,
                         duration: 150_337, canvas: .standard, hasAudio: false)
        let upper = Media(url: URL(fileURLWithPath: "/tmp/upper.mov"), start: 0,
                          duration: 120_000, canvas: .standard, hasAudio: false)
        var draft = Draft()
        draft.append(main)
        draft.append(main)
        let drop = TimelineDrop(destination: .newTrack(before: draft.tracks[0].id), position: 154_000)
        let snapping = TimelineSnapping(playhead: 0, rulerStep: 60_000, tolerance: 5_000)
        XCTAssertEqual(draft.insertionPlacement(for: drop, duration: upper.duration)?.position, 154_000)
        let plan = try XCTUnwrap(draft.insertionPlacement(for: drop, duration: upper.duration, snapping: snapping))
        XCTAssertEqual(plan.position, 152_000)
        XCTAssertEqual(plan.guide, 152_000)
        let inserted = try XCTUnwrap(draft.insert([upper], at: drop, snapping: snapping))
        XCTAssertEqual(inserted.position, plan.position)

        let endPlan = try XCTUnwrap(draft.movePlacement(for: inserted.id, to: 184_000, snapping: snapping))
        XCTAssertEqual(endPlan.position, 182_000)
        XCTAssertEqual(endPlan.guide, 302_000)
        XCTAssertEqual(draft.move(inserted.id, to: 184_000, snapping: snapping)?.end, 302_000)
    }

    func testDragSnapsToPlayheadOrRulerWithoutOverlappingDestinationClips() throws {
        let source = Media(url: URL(fileURLWithPath: "/tmp/source.mov"), start: 0,
                           duration: 120_000, canvas: .standard, hasAudio: false)
        var draft = Draft()
        draft.append(source)
        let settings = TimelineSnapping(playhead: 90_500, rulerStep: 60_000, tolerance: 5_000)
        let free = TimelineDrop(destination: .newTrack(before: nil), position: 93_000)
        let atPlayhead = try XCTUnwrap(draft.insertionPlacement(for: free, duration: source.duration, snapping: settings))
        XCTAssertEqual(atPlayhead.position, 90_000)
        XCTAssertEqual(atPlayhead.guide, 90_000)

        let closeToRuler = TimelineDrop(destination: .newTrack(before: nil), position: 183_000)
        XCTAssertEqual(draft.insertionPlacement(for: closeToRuler, duration: source.duration, snapping: settings)?.guide, 180_000)

        let occupied = TimelineDrop(destination: .track(draft.tracks[0].id), position: 93_000)
        let legal = try XCTUnwrap(draft.insertionPlacement(for: occupied, duration: source.duration, snapping: settings))
        XCTAssertNil(legal.guide)
        XCTAssertEqual(legal.position, 120_000)
    }

    func testAudioPlacementCanBeMovedSplitAndDeletedIndependently() throws {
        let media = Media(url: URL(fileURLWithPath: "/tmp/talking.mov"), start: 30_000,
                          duration: 240_000, canvas: .standard, hasAudio: true)
        var draft = Draft()
        let video = draft.append(media)
        let audio = try XCTUnwrap(draft.audioTracks.first?.placements.first)
        XCTAssertNotEqual(audio.id, video)
        XCTAssertEqual(audio.position, 0)
        XCTAssertEqual(audio.clip.start, 30_000)
        let tail = try XCTUnwrap(draft.split(audio.id, at: 120_000))
        draft.remove(audio.id)
        XCTAssertEqual(draft.move(tail, to: 60_000)?.position, 60_000)
        XCTAssertEqual(draft.tracks[0].placements.first?.clip.duration, 240_000)
        XCTAssertEqual(draft.tracks[0].placements.first?.position, 0)

        let restored = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        XCTAssertEqual(restored.audioTracks[0].placements.first?.id, tail)
        XCTAssertEqual(restored.audioTracks[0].placements.first?.clip.start, 150_000)

        draft.remove(video)
        XCTAssertEqual(draft.audioTracks.first?.placements.first?.position, 60_000)
        XCTAssertEqual(draft.duration, 180_000)
        draft.remove(tail)
        let empty = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        XCTAssertTrue(empty.audioTracks.isEmpty)
    }

    func testLegacyDraftSplitsAudioOnceAndAnOccupiedAudioLaneDoesNotShiftNewMedia() throws {
        let media = Media(url: URL(fileURLWithPath: "/tmp/talking.mov"), start: 0,
                          duration: 120_000, canvas: .standard, hasAudio: true)
        var original = Draft()
        let id = original.append(media)
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
        payload.removeValue(forKey: "audioTracks")
        var draft = try JSONDecoder().decode(Draft.self, from: JSONSerialization.data(withJSONObject: payload))
        let migrated = try XCTUnwrap(draft.audioTracks.first?.placements.first)
        XCTAssertEqual(migrated.clip.mediaID, media.id)

        draft.remove(id)
        draft.append(media)
        XCTAssertEqual(draft.audioTracks.map { $0.placements.first?.position }, [0, 0])
        XCTAssertEqual(draft.tracks[0].placements.first?.position, 0)
        draft.remove(migrated.id)
        let audio = try XCTUnwrap(draft.audioTracks[0].placements.first)
        draft.remove(audio.id)
        let restored = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        XCTAssertTrue(restored.audioTracks.isEmpty)
        XCTAssertEqual(restored.tracks[0].placements.count, 1)
    }

    func testLayerInsertionAndEditingKeepTrackOrderAndOtherClipPositions() throws {
        let media = Media(url: URL(fileURLWithPath: "/tmp/layer.mov"), start: 60_000,
                          duration: 120_000, canvas: .standard, hasAudio: false)
        var draft = Draft()
        let primaryID = try XCTUnwrap(draft.tracks.first?.id)
        let main = draft.append(media)
        let above = try XCTUnwrap(draft.insert([media], at: TimelineDrop(
            destination: .newTrack(before: primaryID), position: 60_120
        )))
        let below = try XCTUnwrap(draft.insert([media], at: TimelineDrop(
            destination: .newTrack(before: nil), position: 180_000
        )))
        XCTAssertEqual(draft.tracks.map { $0.placements.first?.id }, [above.id, main, below.id])
        XCTAssertEqual(draft.placements.map(\.position), [60_000, 0, 180_000])
        XCTAssertEqual(draft.duration, 300_000)

        let upperTrackID = draft.tracks[0].id
        let occupied = TimelineDrop(destination: .track(upperTrackID), position: 90_000)
        XCTAssertEqual(draft.insertionPlacement(for: occupied, duration: media.duration)?.position, 180_000)
        let right = try XCTUnwrap(draft.split(above.id, at: 120_000))
        draft.remove(above.id)
        let restored = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        XCTAssertEqual(restored.tracks.map { $0.placements.first?.id }, [right, main, below.id])
        XCTAssertEqual(restored.placements.map(\.position), [120_000, 0, 180_000])

        draft.remove(right)
        XCTAssertEqual(draft.tracks.count, 2)
        XCTAssertEqual(draft.tracks[0].id, primaryID)
    }

    func testLegacyClipsKeepTheirIDsAndTimingOnThePrimaryTrack() throws {
        let media = Media(url: URL(fileURLWithPath: "/tmp/legacy.mov"), start: 0,
                          duration: 90_000, canvas: .standard, hasAudio: false)
        let clips = [
            Clip(mediaID: media.id, start: 0, duration: 30_000),
            Clip(mediaID: media.id, start: 30_000, duration: 60_000)
        ]
        var fields: [String: Any] = ["name": "旧草稿"]
        fields["media"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode([media]))
        fields["clips"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(clips))
        let draft = try JSONDecoder().decode(Draft.self, from: JSONSerialization.data(withJSONObject: fields))
        XCTAssertEqual(draft.tracks.count, 1)
        XCTAssertTrue(draft.tracks[0].isPrimary)
        XCTAssertEqual(draft.clips, clips)
        XCTAssertEqual(draft.placements.map(\.position), [0, 30_000])
    }

    func testLegacyDraftKeepsCustomCanvasAcrossReloadAndAnEmptyTimeline() throws {
        let legacy = Data(#"{"name":"旧草稿","media":[],"clips":[]}"#.utf8)
        var draft = try JSONDecoder().decode(Draft.self, from: legacy)
        let portrait = Canvas(width: 1080, height: 1920, frameTicks: 2500)
        let media = Media(url: URL(fileURLWithPath: "/tmp/source.mov"), start: 0,
                          duration: 60_000, canvas: .standard, hasAudio: false)
        draft.setCustomCanvas(portrait)
        let id = draft.append(media)
        XCTAssertEqual(draft.renderCanvas, portrait)

        var restored = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        XCTAssertEqual(restored.clips, draft.clips)
        XCTAssertEqual(restored.renderCanvas, portrait)
        restored.remove(id)
        XCTAssertEqual(restored.renderCanvas, portrait)
        restored.append(media)
        restored.setCustomCanvas(nil)
        XCTAssertEqual(restored.renderCanvas, media.canvas)
    }

    func testFirstClipSetsCanvasWithOneHundredTwentyFPSLimit() {
        let slowMotion = Media(url: URL(fileURLWithPath: "/tmp/slow.mov"), start: 0,
                               duration: 60_000, canvas: Canvas(width: 2160, height: 3840, frameTicks: 250),
                               hasAudio: false)
        var draft = Draft()
        draft.append(slowMotion)

        XCTAssertEqual(draft.renderCanvas, Canvas(width: 2160, height: 3840, frameTicks: 500))
        XCTAssertEqual(draft.media.first?.canvas.frameRate, 240)
        XCTAssertEqual(draft.frameGrid.nearest(to: 930), 1_000)
    }

    func testSplittingThenDeletingClosesTheGapAndKeepsSourceOffsets() throws {
        let source = Media(url: URL(fileURLWithPath: "/tmp/source.mov"), start: 120_000,
                           duration: 360_000, canvas: .standard, hasAudio: false)
        var draft = Draft()
        let first = draft.append(source)
        draft.append(source)

        XCTAssertNil(draft.split(first, at: 500))
        XCTAssertNil(draft.split(first, at: 359_950))
        let right = try XCTUnwrap(draft.split(first, at: 210_260))
        XCTAssertEqual(draft.clips.map(\.duration), [210_000, 150_000, 360_000])
        XCTAssertEqual(draft.clips[1].start, 330_000)

        draft.remove(first)
        XCTAssertEqual(draft.placements.map(\.position), [0, 150_000])
        XCTAssertEqual(draft.clips.first?.id, right)
        XCTAssertEqual(draft.clips.first?.start, 330_000)
        XCTAssertEqual(draft.duration, 510_000)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("OKut-DraftTests-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = DraftStore(url: url)
        try store.save(draft)
        let restored = try store.load()
        XCTAssertEqual(restored.clips, draft.clips)
        XCTAssertEqual(restored.canvas, source.canvas)
        XCTAssertEqual(restored.media, [source])
    }

    func testBatchSplitTargetsSelectedClipsOrAllTracksAtTheSameFrame() throws {
        let source = Media(url: URL(fileURLWithPath: "/tmp/source.mov"), start: 6000,
                           duration: 60_000, canvas: .standard, hasAudio: true)
        var draft = Draft()
        let video = draft.append(source)
        let audio = try XCTUnwrap(draft.audioTracks.first?.placements.first?.id)
        let upper = try XCTUnwrap(draft.insert([source],
            at: TimelineDrop(destination: .newTrack(before: draft.tracks[0].id), position: 20_000)))
        let future = draft.append(source)
        let original = draft

        XCTAssertFalse(draft.canSplit(at: 41_000, only: [future]))
        XCTAssertTrue(draft.split(at: 0).isEmpty)
        XCTAssertEqual(Set(draft.split(at: 41_000, only: [video]).keys), [video])
        XCTAssertEqual(draft.audioTracks[0].placements.count, 2)
        XCTAssertEqual(draft.track(for: upper.id)?.placements.count, 1)

        draft = original
        let tails = draft.split(at: 41_000)
        XCTAssertEqual(tails.count, 4)
        XCTAssertNotNil(tails[audio])
        XCTAssertNotNil(tails[upper.id])
        XCTAssertNil(tails[future])
        XCTAssertEqual(draft.placements.filter { tails.values.contains($0.id) }.map(\.position),
                       [42_000, 42_000, 42_000, 42_000])
        let upperTail = try XCTUnwrap(draft.placements.first { $0.id == tails[upper.id] })
        XCTAssertEqual(upperTail.clip.start, 28_000)
    }

    func testSplitFallsBackToAllTracksWhenPlayheadIsOutsideSelection() throws {
        let source = Media(url: URL(fileURLWithPath: "/tmp/source.mov"), start: 0,
                           duration: 60_000, canvas: .standard, hasAudio: true)
        var draft = Draft()
        let video = draft.append(source)
        let audio = try XCTUnwrap(draft.audioTracks.first?.placements.first?.id)
        let later = draft.append(source)
        let playhead: Int64 = 24_000

        let group = draft.splitTargets(at: playhead, preferring: [video, later])
        XCTAssertEqual(group, [video, later])
        var selectedCut = draft
        XCTAssertEqual(Set(selectedCut.split(at: playhead, only: group).keys), [video])

        let atStart = draft.splitTargets(at: 60_000, preferring: [later])
        XCTAssertEqual(atStart, [later])
        XCTAssertFalse(draft.canSplit(at: 60_000, only: atStart))
        XCTAssertNil(draft.splitTargets(at: 60_000, preferring: [video]))

        let outOfRange = draft.splitTargets(at: playhead, preferring: [later])
        XCTAssertNil(outOfRange)
        XCTAssertTrue(draft.canSplit(at: playhead, only: outOfRange))
        let tails = draft.split(at: playhead, only: outOfRange)
        XCTAssertEqual(Set(tails.keys), [video, audio])
        XCTAssertEqual(draft.placements.first { $0.id == later }?.position, 60_000)
    }

    func testClipboardKeepsTrimAndPictureWithoutCopyingUnselectedAudio() throws {
        let source = Media(url: URL(fileURLWithPath: "/tmp/source.mov"), start: 6000,
                           duration: 60_000, canvas: .standard, hasAudio: true)
        var draft = Draft()
        let video = draft.append(source)
        let right = try XCTUnwrap(draft.split(video, at: 20_000))
        draft.editVideo(right) { settings in
            settings.width.setKey(at: 0, enabled: true)
            settings.width.setKey(at: 10_000, enabled: true)
            settings.width.edit(125, at: 10_000)
        }
        let original = try XCTUnwrap(draft.placements.first { $0.id == right })
        XCTAssertNil(draft.copyClips([]))
        let clipboard = try XCTUnwrap(draft.copyClips([right]))
        let decoded = try JSONDecoder().decode(TimelineClipboard.self, from: JSONEncoder().encode(clipboard))
        let copies = draft.paste(decoded, at: 22_000)
        let pasted = try XCTUnwrap(copies.first)
        XCTAssertEqual(copies.count, 1)
        XCTAssertEqual(pasted.position, 22_000)
        XCTAssertEqual(draft.tracks.count, 2)
        XCTAssertNotEqual(draft.track(for: pasted.id)?.id, draft.track(for: video)?.id)
        XCTAssertNotEqual(pasted.id, right)
        XCTAssertEqual(pasted.clip.start, original.clip.start)
        XCTAssertEqual(pasted.clip.duration, original.clip.duration)
        XCTAssertEqual(pasted.clip.videoAdjustments, original.clip.videoAdjustments)
        XCTAssertEqual(draft.audioTracks[0].placements.count, 1)

        let audio = try XCTUnwrap(draft.audioTracks.first?.placements.first)
        var otherDraft = Draft()
        let audioCopy = try XCTUnwrap(draft.copyClips([audio.id]))
        let pastedAudio = try XCTUnwrap(otherDraft.paste(audioCopy, at: 10_500).first)
        XCTAssertEqual(pastedAudio.position, 10_000)
        XCTAssertTrue(otherDraft.tracks[0].placements.isEmpty)
        XCTAssertEqual(otherDraft.audioTracks[0].placements, [pastedAudio])
        XCTAssertEqual(otherDraft.media, [source])
    }

    func testPasteGroupKeepsPlayheadOffsetsAndLayerOrderAcrossOccupiedTracks() throws {
        let source = Media(url: URL(fileURLWithPath: "/tmp/source.mov"), start: 0,
                           duration: 60_000, canvas: .standard, hasAudio: false)
        var draft = Draft()
        let video = draft.append(source)
        let upper = try XCTUnwrap(draft.insert([source],
            at: TimelineDrop(destination: .newTrack(before: draft.tracks[0].id), position: 20_000)))
        let clipboard = try XCTUnwrap(draft.copyClips([video, upper.id]))
        let pasted = draft.paste(clipboard, at: 40_000)
        XCTAssertEqual(pasted.map(\.position), [60_000, 40_000])
        // The upper copy fits exactly after the original primary clip. Only the lower copy needs a new lane.
        XCTAssertEqual(draft.tracks.count, 3)
        XCTAssertEqual(draft.tracks[1].placements.map(\.id), [video, pasted[0].id])
        XCTAssertEqual(draft.tracks[2].placements, [pasted[1]])
        XCTAssertEqual(draft.tracks[0].placements, [upper])
        XCTAssertEqual(draft.media, [source])
    }

    func testPasteUsesOriginalTrackThenAnExistingGapThenANewTrack() throws {
        let source = Media(url: nil, start: 0, duration: 20_000, canvas: .standard, hasAudio: false)
        var draft = Draft()
        let id = draft.append(source)
        let primary = draft.tracks[0].id
        let overlay = try XCTUnwrap(draft.insert([source], at: .init(destination: .newTrack(before: primary), position: 80_000)))
        let upper = try XCTUnwrap(draft.track(for: overlay.id)?.id)
        let clipboard = try XCTUnwrap(draft.copyClips([id]))
        func paste(at ticks: Int64, in draft: inout Draft) throws -> UUID {
            let copy = try XCTUnwrap(draft.paste(clipboard, at: ticks).first)
            XCTAssertEqual(copy.position, ticks)
            return try XCTUnwrap(draft.track(for: copy.id)?.id)
        }
        XCTAssertEqual(try paste(at: 20_000, in: &draft), primary)
        XCTAssertEqual(try paste(at: 0, in: &draft), upper)
        XCTAssertEqual(draft.tracks.count, 2)
        XCTAssertNotEqual(try paste(at: 0, in: &draft), upper)
        XCTAssertEqual(draft.tracks.count, 3)
        // The playhead itself is free on both original lanes; the end of the copy hits the overlay.
        XCTAssertEqual(try paste(at: 80_000, in: &draft), primary)
        XCTAssertEqual(try paste(at: 70_000, in: &draft), draft.tracks[1].id)
        XCTAssertEqual(draft.tracks.count, 3)
    }

    func testPasteCanReuseSpaceBetweenCopiedClipsAndRerouteLinkedAudioIndependently() throws {
        let video = Media(url: nil, start: 0, duration: 20_000, canvas: .standard, hasAudio: true)
        var draft = Draft()
        let id = draft.append(video)
        let audio = try XCTUnwrap(draft.alignedCounterparts(for: [id]).first)
        let primary = draft.tracks[0].id, originalAudio = draft.audioTracks[0].id
        let secondID = draft.append(video)
        let second = try XCTUnwrap(draft.move(secondID, to: 60_000))
        let middle = try XCTUnwrap(draft.insert([video], at: .init(destination: .newTrack(before: primary), position: 20_000)))
        let upper = try XCTUnwrap(draft.track(for: middle.id)?.id)
        let clipboard = try XCTUnwrap(draft.copyClips([id, second.id]))
        let pasted = draft.paste(clipboard, at: 0)
        XCTAssertEqual(pasted.map(\.position), [0, 60_000])
        XCTAssertEqual(draft.track(for: pasted[0].id)?.placements.map(\.id), [pasted[0].id, middle.id, pasted[1].id])
        XCTAssertEqual(draft.track(for: pasted[1].id)?.id, upper)

        let pair = try XCTUnwrap(draft.copyClips([id, audio]))
        // Occupy just the audio lane at the destination.
        let sound = try XCTUnwrap(draft.copyClips([audio]))
        _ = draft.paste(sound, at: 100_000)
        let result = draft.paste(pair, at: 100_000)
        XCTAssertEqual(result.map(\.position), [100_000, 100_000])
        XCTAssertEqual(draft.track(for: result[0].id)?.id, primary)
        XCTAssertNotEqual(draft.track(for: result[1].id)?.id, originalAudio)
        XCTAssertEqual(draft.alignedCounterparts(for: [result[0].id]), [result[1].id])
        XCTAssertEqual(draft.alignedCounterparts(for: [id]), [audio])
    }
}
